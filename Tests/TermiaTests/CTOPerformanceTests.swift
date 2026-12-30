import AgentsCore
import AppKit
import AppUI
import RemoteSSH
import SpacesModule
import XCTest
@testable import ChatableModule

/// A CTO used for days: hundreds of messages, more than a hundred workers, 2 MB on disk.
@MainActor
final class CTOPerformanceTests: XCTestCase {
    final class Client: ChatableAgentRunning, @unchecked Sendable {
        final class Handle: ChatableTurnHandle {
            func cancel() {}
            func detach() {}
        }
        struct Turn {
            let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
            let onComplete: @Sendable (ChatableTurnOutcome) -> Void
        }
        private(set) var turns: [Turn] = []

        func runTurn(
            _ request: ChatableTurnRequest,
            onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
            onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
        ) -> ChatableTurnHandle {
            turns.append(Turn(onUpdate: onUpdate, onComplete: onComplete))
            return Handle()
        }
    }

    /// Time the main thread spends working, and its longest stretch without handling an event.
    private final class MainThreadProbe {
        private(set) var busy: TimeInterval = 0
        private(set) var longest: TimeInterval = 0
        private var awakeSince: TimeInterval?
        private var observer: CFRunLoopObserver?

        init() {
            let activities = CFRunLoopActivity([.entry, .afterWaiting, .beforeWaiting, .exit]).rawValue
            observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if activity == .entry || activity == .afterWaiting {
                    awakeSince = now
                } else if let since = awakeSince {
                    busy += now - since
                    longest = max(longest, now - since)
                    awakeSince = nil
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        func stop() { CFRunLoopObserverInvalidate(observer) }
    }

    private static let summary = """
    ## Résultat

    Le correctif est poussé sur `dev` : **12 fichiers** modifiés, 48 tests passent.

    - `Sources/App/Module.swift` : persistance *hors* du thread principal
    - [Commit](https://github.com/example/projet/commit/abcdef) et capture jointe
    1. Compilation propre
    2. Suite complète

    ```swift
    let value = store.load()
    ```

    | Étape | État |
    | --- | --- |
    | Build | OK |

    """

    static func makeDocument(messages count: Int = 850, workers workerCount: Int = 110) -> ChatableTranscriptDocument {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        let workers = (0..<workerCount).map { index in
            CTOWorkerRecord(
                name: "projet \(index) · Correctif", agent: .claude, relativePath: "projet-\(index)",
                directory: index.isMultiple(of: 3) ? "/home/agentia/Projects/projet-\(index)" : "/tmp/projet-\(index)",
                conversationID: "conversation-\(index)", status: .done,
                lastSummary: String(repeating: summary, count: 6),
                turns: (0..<4).map { _ in
                    CTOWorkerTurn(prompt: String(repeating: "Consigne détaillée. ", count: 60),
                                  response: String(repeating: summary, count: 6),
                                  activities: (0..<30).map { "Lecture de Sources/App/Fichier\($0).swift" }, finishedAt: start)
                },
                createdAt: start, updatedAt: start, closedAt: start
            )
        }
        let messages: [ChatableMessage] = (0..<count).map { index in
            switch index % 8 {
            case 0, 3: return ChatableMessage(role: .user, agent: .claude, text: "Demande \(index) : corrige la lenteur et vérifie.")
            case 5: return ChatableMessage(role: .system, text: "↳ projet \(index) terminé")
            case 6 where index / 8 < workerCount:
                return ChatableMessage(role: .workerCard, agent: .claude, text: "projet", workerID: workers[index / 8].id)
            default: return ChatableMessage(role: .assistant, agent: .claude, text: "Réponse \(index)\n\n" + summary)
            }
        }
        return ChatableTranscriptDocument(messages: messages, ctoWorkers: workers)
    }

    private func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func makeChat(_ document: ChatableTranscriptDocument) throws -> (ChatableView, Client, NSScrollView) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cto-long-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        try store.save(document)
        let client = Client()
        let view = ChatableView(state: ChatableTabState(directory: root.path, agent: .claude, mode: .cto),
                                connection: nil, transcriptStore: store, agentClient: client)
        view.inspectAgentAvailability = { _ in [] }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        addTeardownBlock { @MainActor in window.close() }
        view.layoutSubtreeIfNeeded()
        settle(0.1)
        return (view, client, view.transcriptView)
    }

    private func scroll(_ scroll: NSScrollView, to y: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func labels(startingWith text: String, in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { subview -> [NSTextField] in
            ((subview as? NSTextField).map { $0.stringValue.hasPrefix(text) ? [$0] : [] } ?? []) + labels(startingWith: text, in: subview)
        }
    }

    func testOnlyTheEndOfALongConversationHasViews() throws {
        let (view, client, scroll) = try makeChat(Self.makeDocument(messages: 400, workers: 40))
        XCTAssertEqual(view.renderedMessageCount, ChatableView.transcriptPageSize)
        for index in 0..<15 {
            view.submit(prompt: "Suite \(index)")
            client.turns[index].onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: "Réponse \(index)")))
            settle(0.03)
        }
        XCTAssertLessThanOrEqual(view.renderedMessageCount, ChatableView.transcriptPageSize + 20)
        XCTAssertEqual(view.transcript.messages.count, 430, "What has no view stays in the conversation")
        XCTAssertTrue(view.isPinnedToBottom)
        XCTAssertEqual(labels(startingWith: "Suite 14", in: scroll).count, 1)
    }

    func testScrollingUpBringsEarlierMessagesBackWithoutMovingTheText() throws {
        let (view, client, scroll) = try makeChat(Self.makeDocument(messages: 200, workers: 20))
        XCTAssertTrue(labels(startingWith: "Demande 0 ", in: scroll).isEmpty)
        self.scroll(scroll, to: 300)
        let visible = try XCTUnwrap(labels(startingWith: "Demande", in: scroll).first {
            $0.convert($0.bounds, to: scroll.contentView).minY > scroll.contentView.bounds.minY
        })
        func place() -> CGFloat { visible.convert(visible.bounds, to: view).minY }
        let before = place()
        settle(0.2)
        XCTAssertGreaterThan(view.renderedMessageCount, ChatableView.transcriptPageSize)
        XCTAssertNotNil(visible.window, "The rows being read are kept")
        XCTAssertEqual(place(), before, accuracy: 1)

        // New messages do not drop the rows above the reader.
        let rendered = view.renderedMessageCount
        view.enqueuePrompt(text: "En attente")
        client.turns.last?.onUpdate(.textDelta("Texte"))
        settle(0.1)
        XCTAssertGreaterThanOrEqual(view.renderedMessageCount, rendered)
        XCTAssertEqual(place(), before, accuracy: 1)

        for _ in 0..<12 where labels(startingWith: "Demande 0 ", in: scroll).isEmpty {
            self.scroll(scroll, to: 0)
            settle(0.1)
        }
        XCTAssertEqual(labels(startingWith: "Demande 0 ", in: scroll).count, 1, "The first message can be reached")
        XCTAssertEqual(view.renderedMessageCount, 200)

        view.submit(prompt: "Retour à la fin")
        settle(0.1)
        XCTAssertEqual(view.renderedMessageCount, ChatableView.transcriptPageSize)
        XCTAssertTrue(view.isPinnedToBottom)
    }

    func testTheCardOfAnOldWorkerCanStillBeRevealed() throws {
        let document = Self.makeDocument(messages: 400, workers: 40)
        let worker = try XCTUnwrap(document.ctoWorkers?.first)
        let (view, _, scroll) = try makeChat(document)
        XCTAssertNil(view.activeWorkerCardRows[worker.id])
        XCTAssertTrue(view.focusWorkerCard(id: worker.id))
        let card = try XCTUnwrap(view.activeWorkerCardRows[worker.id]?.last)
        XCTAssertTrue(scroll.contentView.bounds.intersects(card.convert(card.bounds, to: scroll.contentView)))
    }

    func testAWorkerInProgressOnlyRefreshesItsOwnCard() throws {
        let (view, client, _) = try makeChat(Self.makeDocument(messages: 60, workers: 8))
        let finished = try XCTUnwrap(view.activeWorkerCardRows.values.first?.first)
        let running = try view.ctoSpawnWorker(.init(name: "Migration", path: "app", prompt: "Tâche", agent: .claude))
        settle(0.05)
        finished.metaLabel.stringValue = "intact"
        client.turns[0].onUpdate(.activity("Compilation"))
        settle(0.2)
        XCTAssertEqual(finished.metaLabel.stringValue, "intact")
        let card = try XCTUnwrap(view.activeWorkerCardRows[running.id]?.first)
        XCTAssertEqual(card.worker.liveActivity, "Compilation")
        XCTAssertEqual(labels(startingWith: "Compilation", in: card).count, 1)
    }

    func testClosingAWorkerKeepsTheOtherRowsOfTheList() throws {
        let workers = try XCTUnwrap(Self.makeDocument(messages: 0, workers: 30).ctoWorkers)
        let controller = CTOClosedWorkersController(workers: Array(workers.dropLast()))
        _ = controller.view
        let known = controller.rows
        var latest = try XCTUnwrap(workers.last)
        latest.closedAt = Date()
        controller.update(workers: workers.dropLast() + [latest])
        XCTAssertEqual(controller.rows.count, 30)
        XCTAssertEqual(controller.rows.first?.worker.id, latest.id)
        XCTAssertEqual(controller.rows.dropFirst().map(ObjectIdentifier.init), known.map(ObjectIdentifier.init))
        let places = controller.rows.map { $0.convert($0.bounds, to: controller.view).midY }
        XCTAssertEqual(places, places.sorted(by: controller.view.isFlipped ? (<) : (>)), "Same order on screen")
        controller.update(workers: Array(workers.prefix(2)))
        XCTAssertEqual(controller.rows.map(\.worker.id), workers.prefix(2).map(\.id))
        XCTAssertEqual(controller.rows.first?.superview?.subviews.count, 2)
    }

    func testScreenshotsAreKeptAtTheSizeTheyAreShown() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID()).png")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 3000, pixelsHigh: 2000, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
        let view = NSImageView()
        ChatThumbnail.load(file.path, size: NSSize(width: 120, height: 84), symbolSize: 16, into: view)
        for _ in 0..<50 where view.image == nil { settle(0.02) }
        let image = try XCTUnwrap(view.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(image.width, 240)
        XCTAssertEqual(image.height, 160)
        let again = NSImageView()
        ChatThumbnail.load(file.path, size: NSSize(width: 120, height: 84), symbolSize: 16, into: again)
        XCTAssertTrue(again.image === view.image, "Shown at once the second time")
        let missing = NSImageView()
        ChatThumbnail.load("/absent.png", size: NSSize(width: 120, height: 84), symbolSize: 16, into: missing)
        XCTAssertNotNil(missing.image)
    }

    /// `CTO_PERF=1` prints the figures; `CTO_PERF_TRANSCRIPT` measures a copy of a real transcript instead.
    func testMeasureLongConversation() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CTO_PERF"] != nil else { throw XCTSkip("CTO_PERF absent.") }
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cto-perf-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        if let path = environment["CTO_PERF_TRANSCRIPT"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: store.url)
        } else {
            try store.save(Self.makeDocument())
        }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: store.url.path)[.size] as? Int)
        var report = ["transcript : \(size / 1024) Kio"]
        func time(_ label: String, _ work: () throws -> Void) rethrows {
            let start = ProcessInfo.processInfo.systemUptime
            try work()
            report.append("\(label) : \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
        }
        func probe(_ label: String, _ work: () throws -> Void) rethrows {
            let start = ProcessInfo.processInfo.systemUptime
            let probe = MainThreadProbe()
            try work()
            probe.stop()
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            report.append("\(label) : occupé \(Int(probe.busy / elapsed * 100)) %, blocage max \(Int(probe.longest * 1000)) ms")
        }

        let client = Client()
        let ctoStore = CTOStateStore(url: root.appendingPathComponent("cto.json"))
        let view = ChatableView(state: ChatableTabState(directory: root.path, agent: .claude, mode: .cto),
                                connection: nil, transcriptStore: store, agentClient: client)
        view.inspectAgentAvailability = { _ in [] }
        view.onTranscriptSaved = { transcript in
            ctoStore.saveLater(CTOPersistedState(workspace: CTOWorkspace(directory: root.path), transcript: transcript))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        time("ouverture") {
            window.contentView = view
            view.layoutSubtreeIfNeeded()
        }
        settle(0.5)

        try time("lancement d’un worker") { _ = try view.ctoSpawnWorker(.init(name: "Migration", path: "app", prompt: "Tâche", agent: .claude)) }
        settle(0.5)
        let worker = try XCTUnwrap(client.turns.last)
        probe("worker en streaming") {
            for step in 0..<60 {
                worker.onUpdate(.activity("Étape \(step)"))
                worker.onUpdate(.textDelta("Progression \(step). "))
                settle(0.05)
            }
        }
        report.append("messages affichés : \(view.renderedMessageCount)")
        time("envoi d’un message") { view.submit(prompt: "Fais le point") }
        settle(0.5)
        let turn = try XCTUnwrap(client.turns.last)
        probe("réponse en streaming") {
            for _ in 0..<60 {
                turn.onUpdate(.textDelta(String(Self.summary.prefix(120)) + "\n"))
                settle(0.05)
            }
        }
        report.append("messages affichés : \(view.renderedMessageCount)")
        probe("réponse et worker en streaming") {
            for step in 0..<60 {
                turn.onUpdate(.textDelta("Une phrase de plus dans la réponse. "))
                worker.onUpdate(.activity("Suite \(step)"))
                settle(0.05)
            }
        }
        probe("fin de la réponse") {
            turn.onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: String(repeating: Self.summary, count: 3))))
            settle(1)
        }
        let remote = (0..<12).map { "/home/agentia/Projects/projet-\($0)" }
        time("nom de 12 projets distants") { _ = remote.map { RemotePath.lastComponent(of: $0) } }
        print("CTO_PERF " + report.joined(separator: "\nCTO_PERF "))
    }
}

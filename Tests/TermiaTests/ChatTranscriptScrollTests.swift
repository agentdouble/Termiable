import AgentsCore
import AppKit
import AppUI
import XCTest
@testable import ChatableModule

/// The conversation only moves when the reader scrolls, or when new text pushes it up at the end.
@MainActor
final class ChatTranscriptScrollTests: XCTestCase {
    private final class Client: ChatableAgentRunning, @unchecked Sendable {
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

    private let paragraph = "CTO répartit le travail entre plusieurs agents, suit leur progression et résume ce qui a changé. "

    private func settle(_ seconds: TimeInterval = 0.09) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func makeChat(exchanges: Int = 8, size: NSSize = NSSize(width: 900, height: 600)) throws -> (ChatableView, Client, NSScrollView, NSWindow) {
        _ = NSApplication.shared
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("chat-scroll-\(UUID())").resolvingSymlinksInPath()
        let root = parent.appendingPathComponent("Termiable")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: parent) }
        var messages: [ChatableMessage] = []
        for index in 0..<exchanges {
            messages.append(ChatableMessage(role: .user, agent: .claude, text: "Question \(index) : \(paragraph)"))
            messages.append(ChatableMessage(role: .assistant, agent: .claude, text: "Réponse \(index)\n\n" + String(repeating: paragraph, count: 4)))
        }
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("transcript.json"))
        try store.save(ChatableTranscriptDocument(messages: messages))
        let client = Client()
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .claude, mode: .cto),
            connection: nil, transcriptStore: store, agentClient: client
        )
        view.ctoCompletionDebounceInterval = 0.01
        view.inspectAgentAvailability = { _ in [] }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        settle()
        let scroll = try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSScrollView }.first { $0.documentView is ChatFlippedDocumentView })
        return (view, client, scroll, window)
    }

    private func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    private func distanceToEnd(_ scroll: NSScrollView) -> CGFloat {
        (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY
    }

    private func scrollUp(_ scroll: NSScrollView, by distance: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY - distance))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Place on screen of a message, from the top of the chat.
    private func position(of text: String, in view: ChatableView) throws -> CGFloat {
        view.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix(text) })
        return view.bounds.maxY - label.convert(label.bounds, to: view).maxY
    }

    private func spawn(_ view: ChatableView, _ name: String) throws {
        _ = try view.ctoSpawnWorker(.init(name: name, path: "app", prompt: "Tâche", agent: .claude))
        settle()
    }

    func testToolOutputComingAndGoingNeverPushesTheTextBackAndForth() throws {
        let (view, client, scroll, _) = try makeChat()
        view.submit(prompt: "Fais le point")
        settle()
        let turn = try XCTUnwrap(client.turns.first)
        var positions = [try position(of: "Fais le point", in: view)]
        for step in 0..<6 {
            turn.onUpdate(.activity("Lecture du fichier \(step)"))
            turn.onUpdate(.liveOutput((0..<6).map { "ligne \($0)" }.joined(separator: "\n")))
            settle()
            positions.append(try position(of: "Fais le point", in: view))
            turn.onUpdate(.activity(nil))
            turn.onUpdate(.liveOutput(nil))
            turn.onUpdate(.textDelta(paragraph))
            settle()
            positions.append(try position(of: "Fais le point", in: view))
            XCTAssertEqual(distanceToEnd(scroll), 0, accuracy: 1)
        }
        for (before, after) in zip(positions, positions.dropFirst()) {
            XCTAssertLessThanOrEqual(after, before + 0.5, "The text went back down: \(positions)")
        }
        let last = try XCTUnwrap(positions.last)
        turn.onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: String(repeating: paragraph, count: 6))))
        settle()
        XCTAssertEqual(try position(of: "Fais le point", in: view), last, accuracy: 1, "The end of a reply must not move it")
    }

    func testASmallScrollUpWhileStreamingIsNotUndone() throws {
        let (view, client, scroll, _) = try makeChat()
        view.submit(prompt: "Fais le point")
        client.turns[0].onUpdate(.textDelta(String(repeating: paragraph, count: 12)))
        settle()
        scrollUp(scroll, by: 12)
        let origin = scroll.contentView.bounds.minY
        for _ in 0..<4 {
            client.turns[0].onUpdate(.textDelta(paragraph))
            settle()
            XCTAssertEqual(scroll.contentView.bounds.minY, origin, accuracy: 0.5)
        }
        XCTAssertFalse(view.isPinnedToBottom)
        XCTAssertFalse(view.scrollToBottomButton.isHidden)
        view.scrollToBottomButton.performClick(nil)
        client.turns[0].onUpdate(.textDelta(String(repeating: paragraph, count: 3)))
        settle()
        XCTAssertTrue(view.isPinnedToBottom)
        XCTAssertEqual(distanceToEnd(scroll), 0, accuracy: 1)
    }

    func testWorkersNeverMoveWhatIsBeingRead() throws {
        let (view, client, scroll, _) = try makeChat()
        try spawn(view, "Migration")
        view.submit(prompt: "Repère")
        settle()
        client.turns[1].onUpdate(.textDelta(String(repeating: paragraph, count: 40)))
        settle()
        scrollUp(scroll, by: 450)
        let start = try position(of: "Repère", in: view)
        XCTAssertGreaterThan(start, 110, "The message must be in view, below the header and the workers")

        for step in 0..<4 {
            client.turns[0].onUpdate(.activity("Étape \(step)"))
            client.turns[0].onUpdate(.liveOutput(step.isMultiple(of: 2) ? "a\nb\nc" : nil))
            settle()
            XCTAssertEqual(try position(of: "Repère", in: view), start, accuracy: 1, "worker update \(step)")
        }
        try spawn(view, "Tests")
        XCTAssertEqual(try position(of: "Repère", in: view), start, accuracy: 1, "new card")
        client.turns[0].onComplete(.success(ChatableTurnResult(conversationID: "w", responseText: String(repeating: paragraph, count: 5))))
        settle()
        XCTAssertEqual(try position(of: "Repère", in: view), start, accuracy: 1, "worker finished")
        client.turns[1].onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: String(repeating: paragraph, count: 40))))
        settle(0.2)
        XCTAssertEqual(client.turns.count, 4, "CTO reports the finished worker")
        XCTAssertEqual(try position(of: "Repère", in: view), start, accuracy: 1, "CTO took over")
        XCTAssertFalse(view.isPinnedToBottom)
    }

    func testACardInsertedAboveALongReplyDoesNotMoveTheReply() throws {
        let (view, client, scroll, _) = try makeChat()
        try spawn(view, "Migration")
        view.submit(prompt: "Repère")
        client.turns[1].onUpdate(.textDelta(String(repeating: paragraph, count: 60)))
        settle()
        scrollUp(scroll, by: 60)
        let reply = try XCTUnwrap(descendants(of: view).compactMap { $0 as? ChatMarkdownView }.last)
        let start = reply.convert(reply.bounds, to: view).maxY
        try spawn(view, "Tests")
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(reply.isDescendant(of: view), "Rows on screen are kept, not rebuilt")
        XCTAssertEqual(reply.convert(reply.bounds, to: view).maxY, start, accuracy: 1)
    }

    /// The bar of running workers opens above the conversation and takes room from it.
    func testTheWorkersBarOpensWithoutMovingTheConversation() throws {
        let (view, _, scroll, _) = try makeChat()
        scrollUp(scroll, by: 500)
        let label = try XCTUnwrap(descendants(of: view).compactMap { $0 as? ChatableUserMessageLabel }.first {
            $0.convert($0.bounds, to: scroll.contentView).minY > scroll.contentView.bounds.minY + 100
        })
        let start = label.convert(label.bounds, to: view).maxY
        try spawn(view, "Migration")
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.activeWorkersBar.isHidden)
        XCTAssertEqual(label.convert(label.bounds, to: view).maxY, start, accuracy: 1)
    }

    func testDictationNeverChangesTheHeightOfTheVoiceBar() {
        _ = NSApplication.shared
        let bar = CTOVoiceBarView()
        bar.widthAnchor.constraint(equalToConstant: 600).isActive = true
        var heights: Set<CGFloat> = []
        for (phase, text) in [
            (CTOVoicePhase.listening, ""), (.userSpeaking, "Relance"), (.dictationLocked, String(repeating: paragraph, count: 6)),
            (.transcribing, "Relance les tests"), (.thinking, ""), (.assistantSpeaking, ""), (.error("Micro indisponible"), ""),
        ] {
            bar.update(phase: phase, isMuted: false)
            bar.updateTranscript(text)
            bar.updateLevel(0.9)
            bar.layoutSubtreeIfNeeded()
            heights.insert(bar.frame.height == 0 ? bar.fittingSize.height : bar.frame.height)
        }
        XCTAssertEqual(heights.count, 1, "\(heights)")
    }

    func testARunningWorkerKeepsItsHeightWhateverItIsDoing() {
        _ = NSApplication.shared
        var worker = CTOWorkerRecord(name: "Migration", agent: .claude, relativePath: "app", directory: "/tmp/app", status: .running)
        let card = CTOWorkerCardRowView(worker: worker)
        card.widthAnchor.constraint(equalToConstant: 520).isActive = true
        var heights: Set<CGFloat> = []
        for activity in [nil, "Lecture", String(repeating: paragraph, count: 3), "a\nb\nc"] {
            worker.liveActivity = activity
            worker.liveOutputPreview = activity
            card.update(worker: worker)
            for _ in 0..<2 { card.layoutSubtreeIfNeeded() }
            heights.insert(card.fittingSize.height)
        }
        XCTAssertEqual(heights.count, 1, "\(heights)")
    }

    func testTheEndStaysVisibleWhenTheComposerAndTheWindowChange() throws {
        let (view, _, scroll, window) = try makeChat()
        XCTAssertEqual(distanceToEnd(scroll), 0, accuracy: 1)
        view.inputView.string = "a\nb\nc\nd\ne"
        view.inputView.didChangeText()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(distanceToEnd(scroll), 0, accuracy: 1)
        for width in [560, 1100, 700] as [CGFloat] {
            window.setContentSize(NSSize(width: width, height: 600))
            view.layoutSubtreeIfNeeded()
            settle(0.03)
            XCTAssertEqual(distanceToEnd(scroll), 0, accuracy: 1, "width \(width)")
        }
        XCTAssertTrue(view.isPinnedToBottom)
    }

    func testAUserMessageUsesTheRoomItGetsBackWhenTheWindowWidens() throws {
        let (view, _, _, window) = try makeChat(exchanges: 1)
        func height() throws -> CGFloat {
            view.layoutSubtreeIfNeeded()
            settle(0.03)
            return try XCTUnwrap(descendants(of: view).compactMap { $0 as? ChatableUserMessageLabel }.first).frame.height
        }
        let wide = try height()
        window.setContentSize(NSSize(width: 420, height: 600))
        XCTAssertGreaterThan(try height(), wide)
        window.setContentSize(NSSize(width: 900, height: 600))
        XCTAssertEqual(try height(), wide, accuracy: 0.5)
    }

    /// Writes PNGs of a whole conversation in both appearances when `CTO_SNAPSHOT_DIR` is set.
    func testRenderConversation() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else { throw XCTSkip("CTO_SNAPSHOT_DIR absent.") }
        defer { NSApplication.shared.appearance = nil }
        for (name, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", .darkAqua)] {
            _ = NSApplication.shared
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            func write(_ view: ChatableView, _ file: String) throws {
                view.layoutSubtreeIfNeeded()
                settle(0.3)
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(file)-\(name).png"))
            }
            let (view, client, _, window) = try makeChat(exchanges: 0, size: NSSize(width: 1040, height: 860))
            view.submit(prompt: "Où en est la refonte de l’en-tête ?")
            client.turns[0].onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: """
            La refonte est **terminée** et testée. L’en-tête garde trois contrôles du quotidien, le reste passe dans les réglages.

            - `ChatHeaderPill` remplace les anciens menus
            - La [pull request #42](https://github.com/agentdouble/termia/pull/42) est prête à relire

            ```swift
            header.setControls([.workers, .voice, .settings])
            ```
            """)))
            settle()
            view.submit(prompt: "Parfait. Lance la migration des réglages et vérifie en parallèle que le mode vocal fonctionne toujours après une mise en veille.")
            var done = try view.ctoSpawnWorker(.init(name: "Migration des réglages", path: "app", prompt: "Migre", agent: .claude))
            _ = try view.ctoSpawnWorker(.init(name: "Tests du moteur vocal", path: "app", prompt: "Teste", agent: .codex))
            client.turns[2].onUpdate(.activity("Modification de SettingsStore.swift"))
            client.turns[3].onUpdate(.activity("swift test --filter CTOVoiceEngineTests"))
            client.turns[1].onUpdate(.textDelta("Deux agents sont au travail. Je te résume leurs résultats dès qu’ils ont terminé."))
            client.turns[1].onUpdate(.activity("Lecture de CTOVoiceEngine.swift"))
            client.turns[1].onUpdate(.liveOutput("func resumeAfterWake() async"))
            settle()
            try write(view, "conversation-en-cours")
            view.enqueuePrompt(text: "Pense aussi à vérifier la compatibilité du mode sombre sur l’en-tête")
            view.enqueuePrompt(
                text: "Compare avec la maquette validée",
                attachments: [ChatableImageAttachment(filename: "maquette.png", localPath: "/tmp/maquette.png")]
            )
            try write(view, "conversation-file-attente")
            for queued in view.queuedPrompts {
                view.removeQueuedPrompt(id: queued.id)
            }
            window.setContentSize(NSSize(width: 460, height: 760))
            try write(view, "conversation-etroite")
            window.setContentSize(NSSize(width: 1040, height: 860))
            view.updateVoiceButtonAppearance(forceActiveForPreview: true)
            view.ctoVoiceBar.update(phase: .readyToHold("Option droite (⌥)"), isMuted: false)
            view.ctoVoiceBar.isHidden = !CTOVoiceBarView.shouldBeVisible(for: .readyToHold("Option droite (⌥)"))
            try write(view, "conversation-vocale-repos")
            view.ctoVoiceBar.isHidden = !CTOVoiceBarView.shouldBeVisible(for: .userSpeaking)
            view.ctoVoiceBar.update(phase: .userSpeaking, isMuted: false)
            view.ctoVoiceBar.updateTranscript("Et pense à prévenir l’équipe quand la migration sera terminée")
            view.ctoVoiceBar.updateLevel(0.8)
            try write(view, "conversation-vocale")
            view.ctoVoiceBar.isHidden = !CTOVoiceBarView.shouldBeVisible(for: .assistantSpeaking)
            view.ctoVoiceBar.update(phase: .assistantSpeaking, isMuted: false)
            view.ctoVoiceBar.updateSpeechLevel(0.82)
            try write(view, "conversation-vocale-cto-parle")
            view.ctoVoiceBar.isHidden = true
            view.updateVoiceButtonAppearance(forceActiveForPreview: false)

            view.ctoCompletionDebounceInterval = 60
            client.turns[2].onComplete(.success(ChatableTurnResult(conversationID: "w", responseText: "Les réglages sont migrés sans perte. Aperçu sur [Preview locale](http://localhost:3000/reglages).")))
            client.turns[3].onComplete(.failure("Quota atteint"))
            settle()
            done = try view.ctoReadWorker(id: done.id)
            XCTAssertEqual(done.status, .done)
            client.turns[1].onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: "Deux agents sont au travail. Je te résume leurs résultats dès qu’ils ont terminé.")))
            settle()
            client.turns[4].onComplete(.success(ChatableTurnResult(
                conversationID: "c", responseText: "La migration est prête. Les tests vocaux se sont arrêtés faute de quota.",
                promptChoices: [ChatableQuestionPrompt(question: "Comment continuer ?", options: [
                    ChatablePromptOption(label: "Relancer avec Claude", isRecommended: true), ChatablePromptOption(label: "Attendre le quota"),
                ])]
            )))
            settle()
            try write(view, "conversation-choix")
        }
    }
}

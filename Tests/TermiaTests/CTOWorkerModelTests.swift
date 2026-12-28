import AgentsCore
import AppKit
import RemoteSSH
import XCTest
@testable import ChatableModule

private final class ModelAgentClient: ChatableAgentRunning, @unchecked Sendable {
    private final class Handle: ChatableTurnHandle, @unchecked Sendable { func cancel() {} }
    private(set) var turns: [(request: ChatableTurnRequest, onUpdate: @Sendable (ChatableStreamUpdate) -> Void, onComplete: @Sendable (ChatableTurnOutcome) -> Void)] = []

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        turns.append((request, onUpdate, onComplete))
        return Handle()
    }
}

/// Which model a worker ran with, and how its cards show it.
@MainActor
final class CTOWorkerModelTests: XCTestCase {
    private func record(
        _ agent: SessionAgent = .claude, model: String? = nil, effort: String? = nil,
        used: String? = nil, usedEffort: String? = nil, status: CTOWorkerStatus = .done, conversation: String? = "c"
    ) -> CTOWorkerRecord {
        CTOWorkerRecord(
            name: "Migration", agent: agent, model: model, effort: effort, usedModel: used, usedEffort: usedEffort,
            relativePath: "app", directory: "/tmp/app", conversationID: conversation, status: status,
            lastSummary: "Tout est prêt.", turns: [CTOWorkerTurn(prompt: "Tâche")]
        )
    }

    private func makeManager(_ client: ChatableAgentRunning, workers: [CTOWorkerRecord] = []) throws -> CTOWorkerManager {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cto-models-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let manager = CTOWorkerManager(tabID: UUID(), rootDirectory: root.path, connection: nil, agentClient: client, initialWorkers: workers)
        manager.usedModelDelays = []
        return manager
    }

    private func wait(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    func testModelNamesAreReadable() {
        for (agent, id, name, effort) in [
            (SessionAgent.claude, "opus", "Opus", nil), (.claude, "claude-opus-5-6", "Opus 5.6", nil), (.claude, "claude-opus-5-6[1m]", "Opus 5.6", nil),
            (.claude, "claude-3-5-sonnet-20241022", "Sonnet 3.5", nil), (.claude, "claude-haiku-4-5-20251001", "Haiku 4.5", nil),
            (.codex, "gpt-6.2-sol", "GPT-6.2-Sol", nil), (.codex, "gpt-6-luna", "GPT-6-Luna", nil),
            (.agy, "gemini-4-neon-xhigh", "Gemini 4 Neon", "xhigh"), (.agy, "Gemini Neon (High)", "Gemini Neon", "high"),
            (.agy, "claude-opus-5-5-high", "Claude Opus 5.5", "high"), (.agy, "gemini-pro-orchestrator", "Gemini Pro Orchestrator", nil),
        ] as [(SessionAgent, String, String, String?)] {
            let readable = CTOWorkerModelName(id, agent: agent)
            XCTAssertEqual(readable.name, name, id)
            XCTAssertEqual(readable.effort, effort, id)
        }
    }

    func testDisplayPrefersWhatRanAndNeverInventsAModel() {
        XCTAssertEqual(record().modelDisplay, "Modèle par défaut")
        XCTAssertEqual(record(effort: "high").modelDisplay, "Modèle par défaut · High")
        XCTAssertEqual(record(model: "opus", effort: "high").modelDisplay, "Opus · High")
        XCTAssertEqual(record(model: "opus", effort: "high", used: "claude-opus-5-6").modelDisplay, "Opus 5.6 · High")
        XCTAssertEqual(record(used: "claude-opus-5-6", usedEffort: "medium").modelDisplay, "Opus 5.6 · Medium")
        XCTAssertEqual(record(.agy, model: "gemini-4-neon-xhigh", effort: "xhigh").modelDisplay, "Gemini 4 Neon · XHigh")
        let control = record(model: "opus", used: "claude-opus-5-6", usedEffort: "medium").toControlDictionary()
        XCTAssertEqual([control["model"], control["effort"]] as? [String], ["claude-opus-5-6", "medium"])
    }

    func testAgentsAnnounceTheirModel() {
        let start = Data(#"{"type":"system","subtype":"init","session_id":"s","model":"claude-opus-5-6[1m]"}"#.utf8)
        XCTAssertEqual(ClaudeStreamEvent.parseAll(line: start), [.session("s"), .model("claude-opus-5-6[1m]")])
        func message(parent: String) -> Data {
            Data(#"{"type":"stream_event","session_id":"s","parent_tool_use_id":\#(parent),"event":{"type":"message_start","message":{"model":"claude-haiku-5-5"}}}"#.utf8)
        }
        XCTAssertEqual(ClaudeStreamEvent.parseAll(line: message(parent: "null")), [.model("claude-haiku-5-5")])
        XCTAssertEqual(ClaudeStreamEvent.parseAll(line: message(parent: #""tool""#)), [], "A subagent does not speak for the worker")
        let agy = Data(#"{"event":"init","conversation_id":"a","init":{"model":"gemini-4-neon-low"}}"#.utf8)
        XCTAssertEqual(ChatableAgyStreamEvent.parse(line: agy), .initialized(conversationID: "a", model: "gemini-4-neon-low"))
    }

    func testAWorkerLaunchedWithoutModelShowsTheOneItRanWithAndFollowsAChangeOnResume() throws {
        let client = ModelAgentClient()
        let manager = try makeManager(client)
        let answers = Answers()
        manager.usedModelReader = { conversations, _ in answers.read(conversations) }
        let id = try manager.spawnWorker(CTOWorkerSpawnOptions(prompt: "Fais", agent: .claude)).id
        XCTAssertEqual(manager.worker(id: id)?.modelDisplay, "Modèle par défaut")
        client.turns[0].onUpdate(.conversationID("c"))
        client.turns[0].onUpdate(.model("claude-sonnet-5-6"))
        XCTAssertTrue(wait { manager.worker(id: id)?.modelDisplay == "Sonnet 5.6" })
        answers.use = AgentModelUse(model: "claude-sonnet-5-6", effort: "medium")
        client.turns[0].onComplete(.success(ChatableTurnResult(conversationID: "c", responseText: "OK")))
        XCTAssertTrue(wait { manager.worker(id: id)?.modelDisplay == "Sonnet 5.6 · Medium" })

        try manager.sendToWorker(id: id, prompt: "Encore")
        XCTAssertEqual(client.turns[1].request.agent, .claude)
        client.turns[1].onUpdate(.model("claude-opus-5-6"))
        XCTAssertTrue(wait { manager.worker(id: id)?.modelDisplay == "Opus 5.6" }, "The effort of the previous model is not carried over")
        answers.use = AgentModelUse(model: "claude-opus-5-6", effort: "high")
        client.turns[1].onComplete(.failure("Quota"))
        XCTAssertTrue(wait { manager.worker(id: id)?.modelDisplay == "Opus 5.6 · High" })
    }

    func testASessionReadDuringATurnOnlyFillsWhatIsMissing() {
        var worker = record(used: "claude-opus-5-6", status: .running)
        worker.record(AgentModelUse(model: "claude-sonnet-5-6", effort: "low"))
        XCTAssertEqual(worker.modelDisplay, "Opus 5.6", "The session may still describe the previous turn")
        worker.record(AgentModelUse(model: "claude-opus-5-6", effort: "high"))
        XCTAssertEqual(worker.modelDisplay, "Opus 5.6 · High")
    }

    func testWorkersSavedEarlierGetTheirModelBack() throws {
        let saved = Data(#"{"id":"\#(UUID())","name":"Ancien","agent":"codex","relativePath":"app","directory":"/tmp/app","conversationID":"c","status":"done","lastSummary":"","turns":[],"createdAt":0,"updatedAt":0}"#.utf8)
        let old = try JSONDecoder().decode(CTOWorkerRecord.self, from: saved)
        XCTAssertEqual(old.modelDisplay, "Modèle par défaut")
        let manager = try makeManager(ModelAgentClient(), workers: [old, record(.agy, conversation: nil)])
        manager.usedModelReader = { conversations, _ in
            Dictionary(uniqueKeysWithValues: conversations.map { ($0, AgentModelUse(model: "gpt-6-luna", effort: "low")) })
        }
        var persisted = false
        manager.onWorkersChanged = { persisted = persisted || $1 }
        manager.readMissingUsedModels()
        XCTAssertTrue(wait { manager.workers[0].modelDisplay == "GPT-6-Luna · Low" })
        XCTAssertTrue(persisted)
        XCTAssertEqual(manager.workers[1].modelDisplay, "Modèle par défaut", "No conversation to read it from")
    }

    func testRemoteAnswersAreMatchedToTheirConversation() throws {
        let id = UUID().uuidString
        let conversations = [CTOWorkerModelReader.Conversation(agent: .codex, id: id), .init(agent: .claude, id: id)]
        let output = Data(#"{"codex:\#(id.lowercased())":{"model":"gpt-6-luna","effort":null}}"#.utf8)
        XCTAssertEqual(CTOWorkerModelReader.parse(output, conversations: conversations), [conversations[0]: AgentModelUse(model: "gpt-6-luna")])
        XCTAssertEqual(CTOWorkerModelReader.parse(Data("erreur".utf8), conversations: conversations), [:])
    }

    /// The script sent over SSH reads a session like the local store does.
    func testRemoteScriptReadsASession() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("remote-models-\(UUID())")
        let folder = home.appendingPathComponent(".claude/projects/-app")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let id = UUID().uuidString.lowercased()
        try #"{"type":"assistant","isSidechain":false,"effort":"high","message":{"model":"claude-opus-5-6"}}"#
            .write(to: folder.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8)
        let result = try SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["HOME=\(home.path)", "python3", "-c", CTOWorkerModelReader.remoteScript, "claude:\(id)", "codex:\(id)", "agy:\(id)"],
            timeout: 20
        )
        XCTAssertEqual(result.terminationStatus, 0, String(decoding: result.stderr, as: UTF8.self))
        let claude = CTOWorkerModelReader.Conversation(agent: .claude, id: id)
        XCTAssertEqual(CTOWorkerModelReader.parse(result.stdout, conversations: [claude, .init(agent: .codex, id: id)]),
                       [claude: AgentModelUse(model: "claude-opus-5-6", effort: "high")])
    }

    func testEveryCardShowsTheModelInFullEvenWhenNarrow() throws {
        _ = NSApplication.shared
        var worker = record(.agy, model: "gemini-4-neon-xhigh", effort: "xhigh", status: .running)
        worker.name = "Refonte complète de la barre latérale et de ses contrôles"
        worker.liveActivity = "Modification de ChatableView.swift dans le module Chatable"
        let expected = "Gemini 4 Neon · XHigh"

        let active = CTOActiveWorkerCard(worker: worker)
        active.layoutSubtreeIfNeeded()
        XCTAssertEqual(active.modelLabel.stringValue, expected)
        XCTAssertGreaterThanOrEqual(active.modelLabel.frame.width, active.modelLabel.intrinsicContentSize.width - 1)

        let card = CTOWorkerCardRowView(worker: worker)
        card.widthAnchor.constraint(equalToConstant: 360).isActive = true
        card.layoutSubtreeIfNeeded()
        XCTAssertTrue(card.metaLabel.stringValue.hasPrefix("AGY · \(expected)"))
        let shown = ("AGY · \(expected)…" as NSString).size(withAttributes: [.font: card.metaLabel.font!]).width
        XCTAssertGreaterThanOrEqual(card.metaLabel.frame.width, shown)

        worker.status = .done
        let row = CTOClosedWorkerRow(worker: worker)
        XCTAssertTrue(row.accessibilityLabel()?.contains(expected) == true)
        XCTAssertTrue(texts(in: row).contains { $0.hasPrefix(expected) })
    }

    private func texts(in view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
    }
}

private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var current: AgentModelUse?
    var use: AgentModelUse? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func read(_ conversations: [CTOWorkerModelReader.Conversation]) -> [CTOWorkerModelReader.Conversation: AgentModelUse] {
        guard let use else { return [:] }
        return Dictionary(uniqueKeysWithValues: conversations.map { ($0, use) })
    }
}

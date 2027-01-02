import AgentsCore
import AppKit
import XCTest
@testable import ChatableModule

private final class GaugeStubHandle: ChatableTurnHandle, @unchecked Sendable {
    func cancel() {}
}

private final class GaugeManualClient: ChatableAgentRunning, @unchecked Sendable {
    struct Turn {
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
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
        lock.withLock { recorded.append(Turn(onUpdate: onUpdate, onComplete: onComplete)) }
        return GaugeStubHandle()
    }
}

private final class GaugeUpdateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ChatableUsageSummary] = []

    var values: [ChatableUsageSummary] { lock.withLock { stored } }

    func record(_ update: ChatableStreamUpdate) {
        if case .usage(let usage) = update { lock.withLock { stored.append(usage) } }
    }
}

@MainActor
final class CTOContextGaugeTests: XCTestCase {
    private func gauge(
        tokens: Int,
        agent: SessionAgent = .claude,
        configured: Int = 200_000
    ) -> CTOContextGauge {
        let usage = tokens > 0 ? ChatableUsageSummary(inputTokens: tokens, outputTokens: 900) : nil
        return CTOContextGauge(
            evaluation: CTOContextCompaction.evaluate(
                usage: usage, agent: agent, modelHint: nil, configuredThreshold: configured
            ),
            configuredThreshold: configured
        )
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("cto-gauge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeView(
        _ root: URL,
        agent: SessionAgent,
        client: ChatableAgentRunning,
        threshold: Int = 200_000
    ) -> ChatableView {
        // Pinned models: otherwise the window follows whatever this machine's CLIs are configured with.
        let view = ChatableView(
            state: ChatableTabState(
                directory: root.path,
                agent: agent,
                mode: .cto,
                modelOverrides: [
                    "agy": "gemini-4-neon-high",
                    "claude": "claude-sonnet-4-6",
                    "codex": "gpt-6.2-sol",
                    "opencode": "openai/gpt-6.1-sol",
                    "pi": "anthropic/claude-sonnet-4-6",
                ],
                autoCompactThresholdTokens: threshold
            ),
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("\(agent.rawValue).json")),
            agentClient: client
        )
        view.inspectAgentAvailability = { _ in [] }
        return view
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testTextShowsLoadAgainstEffectiveThreshold() {
        // A 200k window triggers at 85 %, not at the 200k written in the settings.
        XCTAssertEqual(gauge(tokens: 64_213).text, "64k / 170k")
        XCTAssertEqual(gauge(tokens: 64_213, agent: .agy).text, "64k / 200k")
        XCTAssertEqual(gauge(tokens: 0).text, "– / 170k")
        XCTAssertEqual(gauge(tokens: 64_213, configured: 0).text, "64k")
        XCTAssertNil(gauge(tokens: 0, configured: 0).text)
        // Output tokens are not part of the trigger, hence not part of the gauge.
        XCTAssertEqual(gauge(tokens: 999).tokens, 999)
    }

    func testNeverReadsFullBeforeTheTrigger() {
        XCTAssertEqual(gauge(tokens: 169_999).text, "169k / 170k")
        XCTAssertEqual(gauge(tokens: 170_000).text, "170k / 170k")
        XCTAssertEqual(CTOContextGauge.shortCount(999), "999")
        XCTAssertEqual(CTOContextGauge.shortCount(999_999), "999k")
        XCTAssertEqual(CTOContextGauge.shortCount(1_000_000), "1M")
        XCTAssertEqual(CTOContextGauge.shortCount(1_250_000), "1.2M")
    }

    func testLevelChangesStrictlyAbove75And90Percent() {
        XCTAssertEqual(gauge(tokens: 150_000, agent: .agy).level, .normal)
        XCTAssertEqual(gauge(tokens: 150_001, agent: .agy).level, .warning)
        XCTAssertEqual(gauge(tokens: 180_000, agent: .agy).level, .warning)
        XCTAssertEqual(gauge(tokens: 180_001, agent: .agy).level, .critical)
        XCTAssertEqual(gauge(tokens: 900_000, agent: .agy, configured: 0).level, .normal)
    }

    func testDetailsExplainTheClampedThreshold() {
        XCTAssertEqual(gauge(tokens: 64_213).details, [
            "Contexte : 64\u{202F}213 tokens",
            "Compaction à 170\u{202F}000 tokens (85 % de 200k)",
        ])
        XCTAssertEqual(gauge(tokens: 0, agent: .agy).details, [
            "Contexte : pas encore mesuré",
            "Compaction à 200\u{202F}000 tokens",
        ])
        XCTAssertEqual(gauge(tokens: 0, configured: 0).details.last, "Compaction automatique désactivée")
    }

    func testViewFollowsEveryAgentThroughExchangesCompactionAndNewThread() throws {
        _ = NSApplication.shared
        for agent in CTOWorkerSettings.selectableAgents {
            let client = GaugeManualClient()
            let view = makeView(try makeTempDir(), agent: agent, client: client)
            let limit = agent == .agy ? "200k" : "170k"
            XCTAssertEqual(view.contextGauge.text, "– / \(limit)", agent.rawValue)
            XCTAssertFalse(view.contextGauge.isHidden)

            view.submit(prompt: "Bonjour")
            let codex: Bool? = agent == .codex ? true : nil
            client.turns[0].onUpdate(.usage(ChatableUsageSummary(
                inputTokens: 12_400, outputTokens: 80, cachedIncludedInInput: codex
            )))
            settle()
            XCTAssertEqual(view.contextGauge.text, "12k / \(limit)", "live update for \(agent.rawValue)")

            client.turns[0].onComplete(.success(ChatableTurnResult(
                conversationID: "thread-\(agent.rawValue)",
                responseText: "Salut",
                usage: ChatableUsageSummary(inputTokens: 64_000, outputTokens: 300, cachedIncludedInInput: codex)
            )))
            settle()
            XCTAssertEqual(view.contextGauge.text, "64k / \(limit)")
            XCTAssertEqual(view.contextGauge.gauge?.tokens, view.ctoCompactionEvaluation().contextTokens)
            XCTAssertEqual(view.contextGauge.gauge?.threshold, view.ctoCompactionEvaluation().effectiveThreshold)

            view.compactCTOContext()
            client.turns[1].onComplete(.success(ChatableTurnResult(
                conversationID: "thread-\(agent.rawValue)", responseText: "Résumé"
            )))
            settle()
            XCTAssertEqual(view.contextGauge.text, "– / \(limit)", "reset after compaction for \(agent.rawValue)")

            view.submit(prompt: "Suite")
            client.turns[2].onComplete(.success(ChatableTurnResult(
                conversationID: "next-\(agent.rawValue)",
                responseText: "Oui",
                usage: ChatableUsageSummary(inputTokens: 3_000, outputTokens: 10, cachedIncludedInInput: codex)
            )))
            settle()
            XCTAssertEqual(view.contextGauge.text, "3k / \(limit)")
            view.resetTapped()
            XCTAssertEqual(view.contextGauge.text, "– / \(limit)")
        }
    }

    func testViewFollowsThresholdAndAgentChangesAndOffersCompaction() throws {
        _ = NSApplication.shared
        let client = GaugeManualClient()
        let view = makeView(try makeTempDir(), agent: .claude, client: client)
        XCTAssertFalse(try XCTUnwrap(view.makeContextMenu().items.last).isEnabled, "nothing to compact yet")

        view.submit(prompt: "Bonjour")
        client.turns[0].onComplete(.success(ChatableTurnResult(
            conversationID: "thread",
            responseText: "Salut",
            usage: ChatableUsageSummary(inputTokens: 64_000, outputTokens: 300)
        )))
        settle()

        view.setCTOAutoCompactThresholdTokens(100_000)
        XCTAssertEqual(view.contextGauge.text, "64k / 100k")
        view.setCTOAutoCompactThresholdTokens(0)
        XCTAssertEqual(view.contextGauge.text, "64k")

        view.selectAgent(.agy)
        XCTAssertTrue(view.contextGauge.isHidden, "no measure and no threshold: nothing to show")
        view.setCTOAutoCompactThresholdTokens(200_000)
        XCTAssertEqual(view.contextGauge.text, "– / 200k")
        view.selectAgent(.claude)
        XCTAssertEqual(view.contextGauge.text, "64k / 170k")

        let compact = try XCTUnwrap(view.makeContextMenu().items.last)
        XCTAssertEqual(compact.title, "Compacter maintenant")
        XCTAssertTrue(compact.isEnabled)
        NSApp.sendAction(try XCTUnwrap(compact.action), to: compact.target, from: compact)
        XCTAssertTrue(view.isCompactingContext)
    }

    func testCodexNeverPublishesItsCumulativeTurnUsage() throws {
        let root = try makeTempDir()
        let stub = root.appendingPathComponent("fake-codex")
        try #"""
        #!/bin/sh
        cat >/dev/null
        printf '%s\n' '{"type":"thread.started","thread_id":"no-rollout"}'
        printf '%s\n' '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Fait"}}'
        printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":983806,"cached_input_tokens":74065,"output_tokens":44}}'
        """#.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let client = ChatableCLIClient(resolveExecutable: { _ in stub }, codexHomeDirectory: root)
        let updates = GaugeUpdateBox()
        let done = expectation(description: "codex turn")
        _ = client.runTurn(
            ChatableTurnRequest(agent: .codex, prompt: "Hi", conversationID: nil, directory: root.path, connection: nil),
            onUpdate: { updates.record($0) },
            onComplete: { outcome in
                if case .success(let result) = outcome {
                    // Without a rollout file, the result still carries what Codex reported.
                    XCTAssertEqual(result.usage?.inputTokens, 983_806)
                } else {
                    XCTFail("Codex turn failed")
                }
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5)
        XCTAssertEqual(updates.values, [])
    }

    func testRenderContextGaugeSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"], !directory.isEmpty else {
            throw XCTSkip("Définir CTO_SNAPSHOT_DIR pour générer les captures de la jauge")
        }
        _ = NSApplication.shared
        defer { NSApp.appearance = nil }
        for (theme, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", NSAppearance.Name.darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            for (name, tokens, width) in [
                ("vide", 0, 900.0), ("normal", 64_000, 900), ("proche", 156_000, 900),
                ("critique", 196_000, 900), ("etroit", 196_000, 460),
            ] {
                let root = try makeTempDir()
                let store = ChatableTranscriptStore(url: root.appendingPathComponent("agy.json"))
                try store.save(ChatableTranscriptDocument(
                    messages: [
                        ChatableMessage(role: .user, agent: .agy, text: "Fais le point sur le projet."),
                        ChatableMessage(role: .assistant, agent: .agy, text: "Tout est vert sur `dev`."),
                    ],
                    usageByAgent: tokens > 0
                        ? ["agy": ChatableUsageSummary(inputTokens: tokens, outputTokens: 120)] : [:]
                ))
                let view = ChatableView(
                    state: ChatableTabState(directory: root.path, agent: .agy, mode: .cto),
                    connection: nil,
                    transcriptStore: store,
                    agentClient: GaugeManualClient()
                )
                view.inspectAgentAvailability = { _ in [] }
                let size = NSSize(width: width, height: 360)
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: appearance)
                window.contentView = view
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("cto-contexte-\(name)-\(theme).png")
                )
                window.contentView = nil
            }
        }
    }
}

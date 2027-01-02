import AgentsCore
import AppKit
import AppUI
import XCTest
@testable import ChatableModule
@testable import SpacesModule
@testable import Termia

private final class CompactionStubHandle: ChatableTurnHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    var onCancel: (() -> Void)?

    var cancelled: Bool { lock.withLock { _cancelled } }

    func cancel() {
        let callback: (() -> Void)? = lock.withLock {
            guard !_cancelled else { return nil }
            _cancelled = true
            return onCancel
        }
        callback?()
    }
}

private final class SendableResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ChatableTurnResult?

    var value: ChatableTurnResult? { lock.withLock { stored } }

    func set(_ result: ChatableTurnResult) {
        lock.withLock { stored = result }
    }
}

private final class CompactionManualClient: ChatableAgentRunning, @unchecked Sendable {
    struct Turn {
        let request: ChatableTurnRequest
        let handle = CompactionStubHandle()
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
        let turn = Turn(request: request, onUpdate: onUpdate, onComplete: onComplete)
        lock.withLock { recorded.append(turn) }
        return turn.handle
    }

    func complete(_ index: Int, outcome: ChatableTurnOutcome) {
        let turn = lock.withLock { recorded[index] }
        turn.onComplete(outcome)
    }

    func emit(_ index: Int, _ update: ChatableStreamUpdate) {
        let turn = lock.withLock { recorded[index] }
        turn.onUpdate(update)
    }
}

@MainActor
final class CTOContextCompactionTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("cto-compaction-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("app"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func settle(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ timeout: TimeInterval = 3.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            settle(0.015)
        }
        return condition()
    }

    // MARK: - 1. Persistence & Effective Threshold Calculation

    func testAutoCompactThresholdPersistenceDefaultsAndLegacyDecoding() throws {
        // Fresh default is 200k
        let fresh = ChatableTabState(directory: "/tmp/cto", agent: .agy, mode: .cto)
        XCTAssertEqual(fresh.autoCompactThresholdTokens, 200_000)

        // Legacy JSON missing `autoCompactThresholdTokens` defaults cleanly to 200k
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","directory":"/tmp/cto","agent":"claude","mode":"cto"}"#
        let decodedLegacy = try JSONDecoder().decode(ChatableTabState.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.autoCompactThresholdTokens, 200_000)

        // Negative values clamp to 0 (disabled)
        let negativeJSON = #"{"id":"11111111-1111-1111-1111-111111111111","directory":"/tmp/cto","agent":"agy","mode":"cto","autoCompactThresholdTokens":-500}"#
        let decodedNeg = try JSONDecoder().decode(ChatableTabState.self, from: Data(negativeJSON.utf8))
        XCTAssertEqual(decodedNeg.autoCompactThresholdTokens, 0)

        // Full round-trip for every preset + CTOStateStore persistence
        let root = try makeTempDir()
        let store = CTOStateStore(url: root.appendingPathComponent("cto.json"))
        for threshold in CTOContextCompaction.presetThresholds {
            var workspace = CTOWorkspace(directory: root.path)
            workspace.conversation.autoCompactThresholdTokens = threshold
            let handoff = CTOContextCompactionHandoff(
                summary: "Résumé persistant",
                recentExchanges: [CTOCompactionExchange(user: "Question", assistant: "Réponse")],
                previousContextTokens: 185_000
            )
            let transcript = ChatableTranscriptDocument(pendingCompactionHandoff: handoff)
            try store.save(CTOPersistedState(workspace: workspace, transcript: transcript))

            let reloaded = try XCTUnwrap(try store.load())
            XCTAssertEqual(reloaded.workspace.conversation.autoCompactThresholdTokens, threshold)
            XCTAssertEqual(reloaded.transcript?.pendingCompactionHandoff?.summary, "Résumé persistant")
            XCTAssertEqual(reloaded.transcript?.pendingCompactionHandoff?.recentExchanges.count, 1)
            XCTAssertEqual(reloaded.transcript?.pendingCompactionHandoff?.previousContextTokens, 185_000)
        }

        XCTAssertEqual(
            CTOContextCompaction.presetThresholds.map(CTOContextCompaction.thresholdLabel),
            ["Désactivé", "100 k", "150 k", "200 k", "300 k", "500 k"]
        )
    }

    func testEffectiveThresholdClampsAt85PercentOfModelWindowAndSupportsAllAgents() {
        // Disabled mode (0) never triggers
        XCTAssertNil(CTOContextCompaction.effectiveThresholdTokens(configuredThreshold: 0, contextWindow: 200_000))
        let disabledEval = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 900_000, outputTokens: 2_000),
            agent: .agy,
            modelHint: "gemini-4-neon-high",
            configuredThreshold: 0
        )
        XCTAssertFalse(disabledEval.shouldCompact)
        XCTAssertNil(disabledEval.effectiveThreshold)

        // Default 200k on AGY (1M context window) -> 200k
        let agyBelow = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 20_000, outputTokens: 500, cachedInputTokens: 179_000),
            agent: .agy,
            modelHint: "gemini-4-neon-high",
            configuredThreshold: 200_000
        )
        XCTAssertEqual(agyBelow.contextWindow, 1_000_000)
        XCTAssertEqual(agyBelow.effectiveThreshold, 200_000)
        XCTAssertFalse(agyBelow.shouldCompact)

        let agyAbove = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 20_000, outputTokens: 500, cachedInputTokens: 180_000),
            agent: .agy,
            modelHint: "gemini-4-neon-high",
            configuredThreshold: 200_000
        )
        XCTAssertTrue(agyAbove.shouldCompact)

        // Default 200k on Claude (200k context window) -> clamped to 85% = 170k!
        let claudeBelow = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 10_000, outputTokens: 500, cachedInputTokens: 159_999, contextWindow: 200_000),
            agent: .claude,
            modelHint: "claude-sonnet-4-6",
            configuredThreshold: 200_000
        )
        XCTAssertEqual(claudeBelow.effectiveThreshold, 170_000)
        XCTAssertFalse(claudeBelow.shouldCompact)

        let claudeAtClamp = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 10_000, outputTokens: 500, cachedInputTokens: 160_000, contextWindow: 200_000),
            agent: .claude,
            modelHint: "claude-sonnet-4-6",
            configuredThreshold: 200_000
        )
        XCTAssertTrue(claudeAtClamp.shouldCompact)

        // Claude 1M keeps the configured 200k threshold
        let claude1M = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 180_000, outputTokens: 500),
            agent: .claude,
            modelHint: "claude-opus-4-6[1m]",
            configuredThreshold: 200_000
        )
        XCTAssertEqual(claude1M.contextWindow, 1_000_000)
        XCTAssertEqual(claude1M.effectiveThreshold, 200_000)
        XCTAssertFalse(claude1M.shouldCompact)

        // Lower configured threshold (100k) on 200k window stays 100k (below 170k clamp)
        XCTAssertEqual(
            CTOContextCompaction.effectiveThresholdTokens(configuredThreshold: 100_000, contextWindow: 200_000),
            100_000
        )
        // Higher configured threshold (500k) on 200k window clamps to 170k
        XCTAssertEqual(
            CTOContextCompaction.effectiveThresholdTokens(configuredThreshold: 500_000, contextWindow: 200_000),
            170_000
        )

        // Codex, OpenCode, Pi with default 200k window clamp to 170k
        for agent in [SessionAgent.codex, .opencode, .pi] {
            let eval = CTOContextCompaction.evaluate(
                usage: ChatableUsageSummary(inputTokens: 170_000, outputTokens: 400, cachedIncludedInInput: agent == .codex ? true : nil),
                agent: agent,
                modelHint: nil,
                configuredThreshold: 200_000
            )
            XCTAssertEqual(eval.effectiveThreshold, 170_000, "Agent \(agent.rawValue) should clamp 200k window to 170k")
            XCTAssertTrue(eval.shouldCompact, "Agent \(agent.rawValue) should trigger at 170k")
        }

        // Codex with explicit rollout contextWindow (258,400) clamps 300k threshold to 219,640
        let codexRollout = CTOContextCompaction.evaluate(
            usage: ChatableUsageSummary(inputTokens: 220_000, outputTokens: 300, cachedInputTokens: 200_000, contextWindow: 258_400, cachedIncludedInInput: true),
            agent: .codex,
            modelHint: "gpt-6-luna",
            configuredThreshold: 300_000
        )
        XCTAssertEqual(codexRollout.effectiveThreshold, Int(Double(258_400) * 0.85))
        XCTAssertTrue(codexRollout.shouldCompact)
    }

    // MARK: - 2. Accurate Per-Turn Usage Parsing Across All 5 Agents

    func testPerStepUsageAvoidsCumulativeInflationForAgyClaudeAndCodex() throws {
        // AGY: step_update emits BOTH text_delta and per-step usage; cumulative result must not overwrite it
        let agyLine = Data(#"{"event":"step_update","step_update":{"conversation_id":"agy-1","step_type":"agent_response","state":"DONE","text_delta":"\n","usage":{"input_tokens":2120,"output_tokens":3,"cache_read_tokens":14260}}}"#.utf8)
        let agyEvents = ChatableAgyStreamEvent.parseAll(line: agyLine)
        XCTAssertEqual(agyEvents.count, 2)
        if case .textDelta(let delta, _) = agyEvents[0] {
            XCTAssertEqual(delta, "\n")
        } else {
            XCTFail("Expected textDelta first")
        }
        if case .usage(let u, _) = agyEvents[1] {
            XCTAssertEqual(u.totalContextTokens, 16_380)
        } else {
            XCTFail("Expected usage second")
        }

        // End-to-end AGY CLI stub with cumulative result.usage >> per-step usage
        let root = try makeTempDir()
        let stubAgy = root.appendingPathComponent("fake-agy")
        try #"""
        #!/bin/sh
        printf '%s\n' '{"event":"init","conversation_id":"agy-c1","init":{"model":"gemini-4-neon-high"}}'
        printf '%s\n' '{"event":"step_update","step_update":{"conversation_id":"agy-c1","step_type":"agent_response","state":"DONE","text_delta":"OK\n","usage":{"input_tokens":2120,"output_tokens":3,"cache_read_tokens":14260}}}'
        printf '%s\n' '{"event":"result","result":{"conversation_id":"agy-c1","status":"SUCCESS","response":"OK\n","usage":{"input_tokens":22666,"output_tokens":47,"cache_read_tokens":41987}}}'
        """#.write(to: stubAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubAgy.path)

        let agyClient = ChatableCLIClient(resolveExecutable: { $0 == .agy ? stubAgy : nil })
        let agyExp = expectation(description: "agy turn")
        let agyResult = SendableResultBox()
        _ = agyClient.runTurn(
            ChatableTurnRequest(agent: .agy, prompt: "Hi", conversationID: nil, directory: root.path, connection: nil),
            onUpdate: { _ in },
            onComplete: { outcome in
                if case .success(let res) = outcome { agyResult.set(res) }
                agyExp.fulfill()
            }
        )
        wait(for: [agyExp], timeout: 5)
        XCTAssertEqual(agyResult.value?.usage?.totalContextTokens, 16_380, "AGY must report per-step context load, not cumulative multi-turn sum")

        // Claude: subagent assistant usage ignored, top-level assistant usage preserved while merging result cost + contextWindow
        let stubClaude = root.appendingPathComponent("fake-claude")
        try #"""
        #!/bin/sh
        printf '%s\n' '{"type":"system","subtype":"init","session_id":"cl-1","model":"claude-sonnet-4-6"}'
        printf '%s\n' '{"type":"assistant","session_id":"cl-1","message":{"usage":{"input_tokens":1000,"cache_read_input_tokens":49000,"output_tokens":120},"content":[{"type":"text","text":"Réponse."}]}}'
        printf '%s\n' '{"type":"assistant","session_id":"cl-1","parent_tool_use_id":"toolu_sub","message":{"usage":{"input_tokens":200,"cache_read_input_tokens":5000,"output_tokens":50},"content":[{"type":"text","text":"Subagent"}]}}'
        printf '%s\n' '{"type":"result","is_error":false,"session_id":"cl-1","result":"Réponse.","total_cost_usd":0.14,"usage":{"input_tokens":5000,"cache_read_input_tokens":245000,"output_tokens":600},"modelUsage":{"claude-sonnet-4-6":{"contextWindow":200000}}}'
        """#.write(to: stubClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubClaude.path)

        let claudeClient = ChatableCLIClient(resolveExecutable: { $0 == .claude ? stubClaude : nil })
        let claudeExp = expectation(description: "claude turn")
        let claudeResult = SendableResultBox()
        _ = claudeClient.runTurn(
            ChatableTurnRequest(agent: .claude, prompt: "Hi", conversationID: nil, directory: root.path, connection: nil),
            onUpdate: { _ in },
            onComplete: { outcome in
                if case .success(let res) = outcome { claudeResult.set(res) }
                claudeExp.fulfill()
            }
        )
        wait(for: [claudeExp], timeout: 5)
        XCTAssertEqual(claudeResult.value?.usage?.totalContextTokens, 50_000, "Claude must keep top-level per-call context load (50k), ignoring subagent and cumulative result sum")
        XCTAssertEqual(claudeResult.value?.usage?.contextWindow, 200_000)
        XCTAssertEqual(claudeResult.value?.usage?.costUSD ?? 0, 0.14, accuracy: 0.0001)

        // Codex: local rollout reader returns exact last_token_usage + model_context_window instead of cumulative turn.completed
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        let sessionDir = codexHome.appendingPathComponent("sessions/2027/01/02", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let threadUUID = "01a2d3c3-628c-7743-b203-7846060da96b"
        let rolloutFile = sessionDir.appendingPathComponent("rollout-2027-01-02T01-18-47-\(threadUUID).jsonl")
        try """
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":83806,"cached_input_tokens":74065,"output_tokens":44},"last_token_usage":{"input_tokens":20996,"cached_input_tokens":20924,"output_tokens":6,"reasoning_output_tokens":0},"model_context_window":258400}}}
        """.write(to: rolloutFile, atomically: true, encoding: .utf8)

        let stubCodex = root.appendingPathComponent("fake-codex")
        try """
        #!/bin/sh
        cat >/dev/null
        printf '%s\\n' '{"type":"thread.started","thread_id":"\(threadUUID)"}'
        printf '%s\\n' '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Fait"}}'
        printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":83806,"cached_input_tokens":74065,"output_tokens":44}}'
        """.write(to: stubCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubCodex.path)

        let codexClient = ChatableCLIClient(
            resolveExecutable: { $0 == .codex ? stubCodex : nil },
            codexHomeDirectory: codexHome
        )
        let codexExp = expectation(description: "codex turn")
        let codexResult = SendableResultBox()
        _ = codexClient.runTurn(
            ChatableTurnRequest(agent: .codex, prompt: "Hi", conversationID: nil, directory: root.path, connection: nil),
            onUpdate: { _ in },
            onComplete: { outcome in
                if case .success(let res) = outcome { codexResult.set(res) }
                codexExp.fulfill()
            }
        )
        wait(for: [codexExp], timeout: 5)
        XCTAssertEqual(codexResult.value?.usage?.totalContextTokens, 20_996)
        XCTAssertEqual(codexResult.value?.usage?.contextWindow, 258_400)
    }

    // MARK: - 3. Transparent Auto-Compaction Rotation Across All 5 Agents

    func testAutoCompactionRotatesThreadInjectsHandoffOnceKeeps4ExchangesAndPreservesTimelineAndWorkersForAllAgents() throws {
        _ = NSApplication.shared
        for agent in CTOWorkerSettings.selectableAgents {
            let root = try makeTempDir()
            let client = CompactionManualClient()
            let store = ChatableTranscriptStore(url: root.appendingPathComponent("cto-\(agent.rawValue).json"))
            let closedWorker = CTOWorkerRecord(
                name: "Worker fini",
                agent: agent,
                relativePath: "app",
                directory: root.appendingPathComponent("app").path,
                conversationID: "w-done-\(agent.rawValue)",
                status: .done,
                lastSummary: "Lint OK.",
                turns: [CTOWorkerTurn(prompt: "Vérifie le lint", response: "Lint OK.", finishedAt: Date())],
                closedAt: Date()
            )
            try store.save(ChatableTranscriptDocument(ctoWorkers: [closedWorker]))
            let deterministicModel: String
            switch agent {
            case .agy: deterministicModel = "gemini-4-neon-high"
            case .claude: deterministicModel = "claude-sonnet-4-6"
            case .codex: deterministicModel = "gpt-6.2-sol"
            case .opencode: deterministicModel = "openai/gpt-6.1-sol"
            case .pi: deterministicModel = "anthropic/claude-sonnet-4-6"
            }
            let tab = ChatableTabState(
                directory: root.path,
                agent: agent,
                mode: .cto,
                modelOverrides: [agent.rawValue: deterministicModel],
                autoCompactThresholdTokens: 200_000
            )
            let view = ChatableView(state: tab, connection: nil, transcriptStore: store, agentClient: client)
            view.ctoCompletionDebounceInterval = 60
            view.inspectAgentAvailability = { _ in [] }

            var finishedCallbacks: [String] = []
            view.onCTOAssistantMessageFinished = { _, text in
                finishedCallbacks.append(text)
            }

            // Spawn 1 active running worker alongside the already-closed worker to verify both survive compaction untouched
            let runningWorker = try view.ctoSpawnWorker(.init(
                name: "Worker actif",
                path: "app",
                prompt: "Continue la migration",
                agent: agent
            ))

            let oldThreadID = "old-cto-thread-\(agent.rawValue)"
            let longMessage = "Détail très long " + String(repeating: "A", count: 2_200)

            // Run 5 user/assistant exchanges; turn 5 crosses the effective threshold
            let triggerTokens = agent == .agy ? 205_000 : 175_000
            for idx in 1...5 {
                let promptText = idx == 4 ? longMessage : "Demande \(idx)"
                view.submit(prompt: promptText)
                let turnIndex = client.turns.count - 1
                let usage: ChatableUsageSummary = idx == 5
                    ? ChatableUsageSummary(
                        inputTokens: triggerTokens,
                        outputTokens: 300,
                        cachedIncludedInInput: agent == .codex ? true : nil
                    )
                    : ChatableUsageSummary(
                        inputTokens: 20_000 * idx,
                        outputTokens: 200,
                        cachedIncludedInInput: agent == .codex ? true : nil
                    )
                client.complete(turnIndex, outcome: .success(ChatableTurnResult(
                    conversationID: oldThreadID,
                    responseText: "Réponse \(idx)",
                    usage: usage
                )))
                settle()
            }

            // Compaction must have automatically started a silent internal summary turn on the SAME old thread
            XCTAssertTrue(view.isCompactingContext, "Agent \(agent.rawValue) should start auto-compaction after crossing threshold")
            let summaryTurnIndex = client.turns.count - 1
            let summaryReq = client.turns[summaryTurnIndex].request
            XCTAssertEqual(summaryReq.agent, agent)
            XCTAssertEqual(summaryReq.conversationID, oldThreadID)
            XCTAssertTrue(summaryReq.prompt.contains("[Compaction interne"))
            // Timeline was NOT polluted with any summary user/assistant bubble yet
            XCTAssertEqual(finishedCallbacks.count, 5, "Silent summary must not fire onCTOAssistantMessageFinished")

            // Complete the silent summarization turn
            client.complete(summaryTurnIndex, outcome: .success(ChatableTurnResult(
                conversationID: oldThreadID,
                responseText: "- **Objectif** : Migration CTO \(agent.rawValue)\n- **Décisions** : Tests obligatoires."
            )))
            XCTAssertTrue(waitUntil { !view.isCompactingContext })

            // Verify post-rotation state:
            // 1. CLI conversationID reset to nil
            XCTAssertNil(view.state.conversationID(for: agent), "CLI conversationID must be reset for \(agent.rawValue)")
            // 2. Context usage cleared (indicator hidden)
            XCTAssertNil(view.transcript.usage(for: agent))
            XCTAssertTrue(view.usageLabel.isHidden)
            // 3. Visual chat timeline kept all 5 exchanges intact + discreet separator appended (no summary bubble!)
            let userTexts = view.transcript.messages.filter { $0.role == .user }.map(\.text)
            XCTAssertEqual(userTexts.count, 5)
            XCTAssertEqual(userTexts.first, "Demande 1")
            XCTAssertEqual(userTexts.last, "Demande 5")
            let assistantTexts = view.transcript.messages.filter { $0.role == .assistant }.map(\.text)
            XCTAssertEqual(assistantTexts, ["Réponse 1", "Réponse 2", "Réponse 3", "Réponse 4", "Réponse 5"])
            XCTAssertEqual(finishedCallbacks.count, 5, "Silent compaction turn must never trigger voice/notifications")
            let separator = try XCTUnwrap(view.transcript.messages.last)
            XCTAssertEqual(separator.role, .system)
            XCTAssertTrue(CTOContextCompaction.isCompactionSeparator(separator.text))
            XCTAssertTrue(separator.text.contains(ChatableUsageSummary.formatTokenCount(triggerTokens)))

            // 4. Workers preserved intact (running worker not cancelled!)
            XCTAssertFalse(client.turns[0].handle.cancelled, "Running worker must stay alive across compaction")
            XCTAssertEqual(view.ctoListWorkers().count, 2)
            XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == runningWorker.id })?.status, .running)
            XCTAssertEqual(view.ctoListWorkers().first(where: { $0.id == closedWorker.id })?.status, .done)

            // 5. Pending handoff keeps structured summary + exactly 4 most recent exchanges (2..5, not 1), with truncation
            let handoff = try XCTUnwrap(view.transcript.pendingCompactionHandoff)
            XCTAssertTrue(handoff.summary.contains("Migration CTO \(agent.rawValue)"))
            XCTAssertEqual(handoff.recentExchanges.count, 4)
            XCTAssertEqual(handoff.recentExchanges[0].user, "Demande 2")
            XCTAssertEqual(handoff.recentExchanges[0].assistant, "Réponse 2")
            XCTAssertTrue(handoff.recentExchanges[2].user?.hasSuffix("… [tronqué]") == true)
            XCTAssertEqual(handoff.recentExchanges[3].user, "Demande 5")
            XCTAssertEqual(handoff.recentExchanges[3].assistant, "Réponse 5")

            // 6. Turn 6 runs on a brand-new CLI session (conversationID == nil), receives handoff ONCE, and consumes it
            view.submit(prompt: "On continue sur l’étape 6")
            let freshTurnIndex = client.turns.count - 1
            let freshReq = client.turns[freshTurnIndex].request
            XCTAssertNil(freshReq.conversationID, "Next turn after compaction must start a fresh CLI session for \(agent.rawValue)")
            XCTAssertTrue(freshReq.prompt.contains("[Contexte CTO — Orchestrateur Termiable]"))
            XCTAssertTrue(freshReq.prompt.contains("[Reprise de contexte CTO — Session précédente compactée]"))
            XCTAssertTrue(freshReq.prompt.contains("Migration CTO \(agent.rawValue)"))
            XCTAssertTrue(freshReq.prompt.contains("Demande 2"))
            XCTAssertFalse(freshReq.prompt.contains("Demande 1"), "Only the last 4 exchanges should be carried")
            XCTAssertNil(view.transcript.pendingCompactionHandoff, "Handoff must be consumed upon dispatch")

            let newThreadID = "fresh-cto-thread-\(agent.rawValue)"
            client.complete(freshTurnIndex, outcome: .success(ChatableTurnResult(
                conversationID: newThreadID,
                responseText: "Étape 6 prête.",
                usage: ChatableUsageSummary(inputTokens: 2_800, outputTokens: 120)
            )))
            settle()
            XCTAssertFalse(view.isCompactingContext)
            XCTAssertEqual(view.state.conversationID(for: agent), newThreadID)
            XCTAssertEqual(view.transcript.usage(for: agent)?.totalContextTokens, 2_800)

            // 7. Turn 7 resumes the fresh thread and MUST NOT re-inject the compacted handoff block
            view.submit(prompt: "Étape 7 maintenant")
            let followUpIndex = client.turns.count - 1
            let followUpReq = client.turns[followUpIndex].request
            XCTAssertEqual(followUpReq.conversationID, newThreadID)
            XCTAssertFalse(followUpReq.prompt.contains("[Reprise de contexte CTO"))
            XCTAssertFalse(followUpReq.prompt.contains("Migration CTO \(agent.rawValue)"))

            view.stopAllWorkers()
        }
    }

    // MARK: - 4. Manual /compact, Timeout/Failure Fallback, Queueing & Worker Wakeup

    func testManualCompactWithFocusFailureFallbackTimeoutAndQueuedPrompts() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let client = CompactionManualClient()
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("cto-manual.json"))
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .claude, mode: .cto),
            connection: nil,
            transcriptStore: store,
            agentClient: client
        )
        view.ctoCompletionDebounceInterval = 60
        view.ctoCompactionSummaryTimeout = 0.08

        // Establish initial thread with 2 exchanges
        view.submit(prompt: "Initialise le projet")
        client.complete(0, outcome: .success(ChatableTurnResult(
            conversationID: "claude-old-1",
            responseText: "Projet initialisé.",
            usage: ChatableUsageSummary(inputTokens: 45_000, outputTokens: 300, contextWindow: 200_000)
        )))
        settle()

        // Manual `/compact les tests` -> runs real silent rotation with focus, does NOT add "/compact" user bubble
        view.submit(prompt: "/compact les tests")
        XCTAssertTrue(view.isCompactingContext)
        XCTAssertEqual(client.turns.count, 2)
        XCTAssertEqual(client.turns[1].request.conversationID, "claude-old-1")
        XCTAssertTrue(client.turns[1].request.prompt.contains("les tests"))
        XCTAssertFalse(view.transcript.messages.contains { $0.text.contains("/compact") })

        // User sends a message while compaction is running -> queued cleanly (never interrupts compaction)
        view.submit(prompt: "Lance la suite de tests")
        XCTAssertEqual(view.queuedPrompts.count, 1)

        // Simulate silent summary turn timing out -> cancels handle, falls back to deterministic summary, then drains queue on fresh thread!
        XCTAssertTrue(waitUntil(1.5) { client.turns.count == 3 })
        XCTAssertTrue(client.turns[1].handle.cancelled, "Timed-out summary turn handle must be cancelled")
        XCTAssertFalse(view.isCompactingContext)
        XCTAssertEqual(view.queuedPrompts.count, 0)

        let freshReq = client.turns[2].request
        XCTAssertNil(freshReq.conversationID, "Queued prompt must run on fresh CLI thread after manual /compact")
        XCTAssertTrue(freshReq.prompt.contains("Accent demandé"))
        XCTAssertTrue(freshReq.prompt.contains("les tests"))
        XCTAssertTrue(freshReq.prompt.contains("Initialise le projet"))
        XCTAssertTrue(freshReq.prompt.contains("Lance la suite de tests"))

        // If the fresh turn fails BEFORE getting a conversationID, the handoff must be restored for retry
        client.complete(2, outcome: .failure("Erreur réseau temporaire"))
        settle()
        XCTAssertNotNil(view.transcript.pendingCompactionHandoff, "Unestablished fresh turn failure must preserve handoff")

        // Next prompt retries cleanly with the restored handoff
        view.submit(prompt: "Réessaie les tests")
        XCTAssertEqual(client.turns.count, 4)
        XCTAssertTrue(client.turns[3].request.prompt.contains("[Reprise de contexte CTO"))
        client.complete(3, outcome: .success(ChatableTurnResult(
            conversationID: "claude-new-2",
            responseText: "Tests verts.",
            usage: ChatableUsageSummary(inputTokens: 120_000, outputTokens: 200, contextWindow: 200_000)
        )))
        settle()

        // Lower threshold below current usage (100k < 120k) while idle -> pre-turn compaction triggers before next prompt!
        view.setCTOAutoCompactThresholdTokens(100_000)
        view.submit(prompt: "Vérifie le déploiement")
        XCTAssertTrue(view.isCompactingContext)
        XCTAssertEqual(client.turns.count, 5)
        XCTAssertEqual(client.turns[4].request.conversationID, "claude-new-2")
        XCTAssertEqual(view.queuedPrompts.first?.text, "Vérifie le déploiement")

        // Fail summary turn explicitly -> deterministic fallback rotates cleanly and dispatches queued prompt on fresh thread
        client.complete(4, outcome: .failure("Summarizer unavailable"))
        XCTAssertTrue(waitUntil { client.turns.count == 6 })
        XCTAssertNil(client.turns[5].request.conversationID)
        XCTAssertTrue(client.turns[5].request.prompt.contains("[Reprise de contexte CTO"))
        XCTAssertTrue(client.turns[5].request.prompt.contains("Vérifie le déploiement"))
    }

    func testManualCompactWhileTurnIsRunningDoesNotInterruptActiveTurn() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let client = CompactionManualClient()
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("cto-busy.json"))
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .agy, mode: .cto),
            connection: nil,
            transcriptStore: store,
            agentClient: client
        )

        view.submit(prompt: "Travaille sur le module")
        XCTAssertTrue(view.isRunning)
        XCTAssertEqual(client.turns.count, 1)

        // Typing /compact while busy queues it instead of interrupting the running turn
        view.submit(prompt: "/compact")
        XCTAssertFalse(client.turns[0].handle.cancelled)
        XCTAssertEqual(view.queuedPrompts.map(\.text), ["/compact"])

        // When turn 0 finishes, queued /compact executes compaction immediately
        client.complete(0, outcome: .success(ChatableTurnResult(
            conversationID: "agy-busy-1",
            responseText: "Module terminé.",
            usage: ChatableUsageSummary(inputTokens: 50_000, outputTokens: 200)
        )))
        XCTAssertTrue(waitUntil { view.isCompactingContext && client.turns.count == 2 })
        XCTAssertEqual(client.turns[1].request.conversationID, "agy-busy-1")
        XCTAssertTrue(client.turns[1].request.prompt.contains("[Compaction interne"))
    }

    func testWorkerCompletionOnFreshCompactedThreadInjectsSystemInstructionsAndConsumesHandoff() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let client = CompactionManualClient()
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("cto-worker-wakeup.json"))
        let view = ChatableView(
            state: ChatableTabState(
                directory: root.path,
                agent: .agy,
                mode: .cto,
                modelOverrides: [SessionAgent.agy.rawValue: "gemini-4-neon-high"]
            ),
            connection: nil,
            transcriptStore: store,
            agentClient: client
        )
        view.ctoCompletionDebounceInterval = 0.02

        let worker = try view.ctoSpawnWorker(.init(name: "Audit API", path: "app", prompt: "Audite l’API", agent: .codex))
        view.submit(prompt: "Surveille Audit API")
        client.complete(1, outcome: .success(ChatableTurnResult(
            conversationID: "agy-w1",
            responseText: "Je surveille.",
            usage: ChatableUsageSummary(inputTokens: 210_000, outputTokens: 100)
        )))
        XCTAssertTrue(waitUntil { view.isCompactingContext && client.turns.count == 3 })
        client.complete(2, outcome: .success(ChatableTurnResult(
            conversationID: "agy-w1",
            responseText: "- **Objectif** : Auditer l’API."
        )))
        XCTAssertTrue(waitUntil { !view.isCompactingContext })
        XCTAssertNotNil(view.transcript.pendingCompactionHandoff)

        // Now worker finishes -> CTO wakes up on the fresh compacted thread with full system instructions + handoff!
        client.complete(0, outcome: .success(ChatableTurnResult(
            conversationID: "worker-api-1",
            responseText: "Audit API terminé sans anomalie."
        )))
        XCTAssertTrue(waitUntil { client.turns.count == 4 })

        let wakeupReq = client.turns[3].request
        XCTAssertNil(wakeupReq.conversationID)
        XCTAssertTrue(wakeupReq.prompt.contains("[Contexte CTO — Orchestrateur Termiable]"))
        XCTAssertTrue(wakeupReq.prompt.contains("[Reprise de contexte CTO — Session précédente compactée]"))
        XCTAssertTrue(wakeupReq.prompt.contains("Auditer l’API"))
        XCTAssertTrue(wakeupReq.prompt.contains(worker.id.uuidString))
        XCTAssertNil(view.transcript.pendingCompactionHandoff)
    }

    // MARK: - 5. 15 Closed Workers Cap in CTO Prompt

    func testPromptCapsClosedWorkersTo15MostRecentWhileKeepingAllActiveAndAttentionWorkers() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let running1 = CTOWorkerRecord(
            name: "Actif 1", agent: .claude, relativePath: "app", directory: "/tmp/app",
            status: .running, createdAt: baseDate, updatedAt: baseDate
        )
        let running2 = CTOWorkerRecord(
            name: "Actif 2", agent: .codex, relativePath: "app", directory: "/tmp/app",
            status: .running, createdAt: baseDate, updatedAt: baseDate
        )
        let errored = CTOWorkerRecord(
            name: "Erreur 1", agent: .agy, relativePath: "app", directory: "/tmp/app",
            status: .error, lastError: "Build failed", createdAt: baseDate, updatedAt: baseDate
        )
        let stopped = CTOWorkerRecord(
            name: "Arrêté 1", agent: .opencode, relativePath: "app", directory: "/tmp/app",
            status: .cancelled, createdAt: baseDate, updatedAt: baseDate
        )

        // 20 closed workers with strictly increasing updatedAt (Closed 01 = oldest, Closed 20 = newest)
        let closedWorkers: [CTOWorkerRecord] = (1...20).map { i in
            let ts = baseDate.addingTimeInterval(Double(i * 60))
            return CTOWorkerRecord(
                name: String(format: "Closed %02d", i),
                agent: .pi,
                relativePath: "app",
                directory: "/tmp/app",
                conversationID: "conv-\(i)",
                status: .done,
                createdAt: ts,
                updatedAt: ts,
                closedAt: ts
            )
        }

        // Deliberately pass closed workers in unsorted order
        let allWorkers = [running1, errored] + closedWorkers.shuffled() + [running2, stopped]
        let roster = CTOPromptBuilder.formatWorkerRoster(allWorkers)

        // All active & attention workers MUST be present
        for open in [running1, running2, errored, stopped] {
            XCTAssertTrue(roster.contains("**\(open.name)**"), "Open worker \(open.name) must stay in prompt")
            XCTAssertTrue(roster.contains(open.id.uuidString))
        }

        // 15 most recent closed workers (06..20) MUST be present in descending updatedAt order
        var previousPos = roster.startIndex
        for i in stride(from: 20, through: 6, by: -1) {
            let label = String(format: "**Closed %02d**", i)
            guard let range = roster.range(of: label) else {
                XCTFail("Expected recent closed worker \(label) to be included")
                continue
            }
            XCTAssertGreaterThanOrEqual(range.lowerBound, previousPos, "Closed workers must be sorted by updatedAt descending")
            previousPos = range.lowerBound
        }

        // 5 oldest closed workers (01..05) MUST be excluded
        for i in 1...5 {
            let label = String(format: "**Closed %02d**", i)
            XCTAssertFalse(roster.contains(label), "Old closed worker \(label) should be omitted beyond top 15")
        }

        // Concise surplus notice referencing cto_worker_list / cto_worker_read
        XCTAssertTrue(roster.contains("5 autres workers clôturés masqués"))
        XCTAssertTrue(roster.contains("cto_worker_list"))
        XCTAssertTrue(roster.contains("cto_worker_read"))

        // Exactly 15 closed workers -> NO surplus notice
        let exact15Roster = CTOPromptBuilder.formatWorkerRoster(Array(closedWorkers.prefix(15)))
        XCTAssertFalse(exact15Roster.contains("masqué"))

        // Exactly 16 closed workers -> singular notice
        let sixteenRoster = CTOPromptBuilder.formatWorkerRoster(Array(closedWorkers.prefix(16)))
        XCTAssertTrue(sixteenRoster.contains("1 autre worker clôturé masqué"))

        // Also verified through wrapUserPrompt (both full & follow-up modes)
        for full in [true, false] {
            let prompt = CTOPromptBuilder.wrapUserPrompt(
                "État ?",
                tabID: UUID(),
                rootDirectory: "/tmp",
                projects: [],
                workers: allWorkers,
                isRemoteSSH: false,
                includeFullSystemInstructions: full
            )
            XCTAssertTrue(prompt.contains("**Closed 20**"))
            XCTAssertFalse(prompt.contains("**Closed 01**"))
            XCTAssertTrue(prompt.contains("5 autres workers clôturés masqués"))
        }
    }

    // MARK: - 6. Settings UI Wiring & Visual Snapshots (Light & Dark)

    func testCTOSettingsPopoverExposesAutoCompactSelectorAndPersistsSelection() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("cto-ui.json"))
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .agy, mode: .cto),
            connection: nil,
            transcriptStore: store,
            agentClient: CompactionManualClient()
        )
        view.inspectAgentAvailability = { _ in [] }

        var persisted: [ChatableTabState] = []
        view.onStateChanged = { persisted.append($0) }

        let controller = view.makeCTOSettingsController()
        _ = controller.view
        XCTAssertEqual(view.autoCompactSelector.itemTitles, ["Désactivé", "100 k", "150 k", "200 k", "300 k", "500 k"])
        XCTAssertEqual(view.autoCompactSelector.titleOfSelectedItem, "200 k")

        // Select "Désactivé" via popup action
        view.autoCompactSelector.selectItem(withTitle: "Désactivé")
        NSApp.sendAction(view.autoCompactSelector.action!, to: view.autoCompactSelector.target, from: view.autoCompactSelector)
        XCTAssertEqual(view.state.autoCompactThresholdTokens, 0)
        XCTAssertEqual(persisted.last?.autoCompactThresholdTokens, 0)

        // Select "300 k"
        view.autoCompactSelector.selectItem(withTitle: "300 k")
        NSApp.sendAction(view.autoCompactSelector.action!, to: view.autoCompactSelector.target, from: view.autoCompactSelector)
        XCTAssertEqual(view.state.autoCompactThresholdTokens, 300_000)
        XCTAssertEqual(persisted.last?.autoCompactThresholdTokens, 300_000)
    }

    func testRenderCompactionSettingsAndSeparatorSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"], !directory.isEmpty else {
            throw XCTSkip("Définir CTO_SNAPSHOT_DIR pour générer les captures compaction")
        }
        _ = NSApplication.shared
        let root = try makeTempDir()
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("snap.json"))
        let doc = ChatableTranscriptDocument(
            messages: [
                ChatableMessage(role: .user, agent: .agy, text: "Optimise la gestion du contexte CTO sur tous les agents."),
                ChatableMessage(role: .assistant, agent: .agy, text: "Le seuil de compaction automatique est configuré à **200 k tokens** avec rotation transparente vers un thread neuf."),
                ChatableMessage(role: .system, text: CTOContextCompaction.separatorText(previousContextTokens: 205_400)),
                ChatableMessage(role: .user, agent: .agy, text: "Parfait, vérifie maintenant que le nouveau thread repart léger."),
                ChatableMessage(role: .assistant, agent: .agy, text: "Confirmé : le thread neuf consomme **2.8 k tokens** et conserve tout le contexte utile."),
            ],
            usageByAgent: ["agy": ChatableUsageSummary(inputTokens: 2_800, outputTokens: 120)]
        )
        try store.save(doc)

        for (theme, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", NSAppearance.Name.darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            let view = ChatableView(
                state: ChatableTabState(directory: root.path, agent: .agy, mode: .cto, autoCompactThresholdTokens: 200_000),
                connection: nil,
                transcriptStore: store,
                agentClient: CompactionManualClient()
            )
            view.inspectAgentAvailability = { _ in [] }
            view.applyConfigSnapshot(ChatableAgentConfigSnapshot(
                agent: .agy,
                configuredModel: "gemini-4-neon-high",
                configuredEffort: "high",
                availableModels: [.init(id: "gemini-4-neon-high", label: "Gemini Neon (High)", efforts: [])],
                availableEfforts: []
            ))

            func write(_ content: NSView, _ filename: String, size: NSSize? = nil) throws {
                content.layoutSubtreeIfNeeded()
                let targetSize = size ?? content.fittingSize
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: targetSize),
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: appearance)
                window.contentView = content
                window.setContentSize(targetSize)
                content.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("cto-compaction-\(filename)-\(theme).png")
                )
                window.contentView = nil
            }

            try write(view.makeCTOSettingsController().view, "settings")
            try write(view, "separator", size: NSSize(width: 780, height: 480))
        }
        NSApp.appearance = nil
    }
}

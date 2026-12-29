import AgentsCore
import AppKit
import AppUI
import MimpliControlCore
import RemoteSSH
import SQLite3
import XCTest
@testable import ChatableModule
@testable import Termia

private final class StubCTOWorkerClient: ChatableAgentRunning, @unchecked Sendable {
    private final class Handle: ChatableTurnHandle, @unchecked Sendable { func cancel() {} }
    private let lock = NSLock()
    private var entries: [(request: ChatableTurnRequest, onUpdate: @Sendable (ChatableStreamUpdate) -> Void, onComplete: @Sendable (ChatableTurnOutcome) -> Void)] = []

    var requests: [ChatableTurnRequest] { lock.withLock { entries.map(\.request) } }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        lock.withLock { entries.append((request, onUpdate, onComplete)) }
        return Handle()
    }

    func emit(_ index: Int, _ update: ChatableStreamUpdate) {
        lock.withLock { entries[index].onUpdate }(update)
    }

    func complete(_ index: Int, conversationID: String, text: String) {
        lock.withLock { entries[index].onComplete }(.success(ChatableTurnResult(conversationID: conversationID, responseText: text)))
    }
}

private final class StreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var updatesList: [ChatableStreamUpdate] = []
    private var storedOutcome: ChatableTurnOutcome?

    var updates: [ChatableStreamUpdate] { lock.withLock { updatesList } }
    var outcome: ChatableTurnOutcome? { lock.withLock { storedOutcome } }

    func append(_ update: ChatableStreamUpdate) {
        lock.withLock { updatesList.append(update) }
    }

    func setOutcome(_ outcome: ChatableTurnOutcome) {
        lock.withLock { storedOutcome = outcome }
    }
}

final class OpenCodeAndPiAgentTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-pi-tests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Identities, Icons & Scripts

    func testSessionAgentIncludesOpenCodeAndPiWithIconsAndResumeCommands() {
        XCTAssertTrue(SessionAgent.allCases.contains(.opencode))
        XCTAssertTrue(SessionAgent.allCases.contains(.pi))
        XCTAssertEqual(SessionAgent.usageProviders, [.codex, .claude, .agy])
        XCTAssertEqual(CTOWorkerSettings.selectableAgents, [.agy, .claude, .codex, .opencode, .pi])

        XCTAssertEqual(SessionAgent(application: "opencode"), .opencode)
        XCTAssertEqual(SessionAgent(application: "pi"), .pi)
        XCTAssertEqual(SessionAgent(application: "pi-coding-agent"), .pi)
        XCTAssertEqual(SessionAgent.opencode.title, "OpenCode")
        XCTAssertEqual(SessionAgent.pi.title, "Pi")
        XCTAssertEqual(SessionAgent.opencode.programApplication, "opencode")
        XCTAssertEqual(SessionAgent.pi.programApplication, "pi")

        XCTAssertNotNil(SessionAgentIcons.image(for: .opencode))
        XCTAssertNotNil(SessionAgentIcons.image(for: .pi))
        XCTAssertTrue(SessionAgentIcons.isTemplate(.opencode))
        XCTAssertTrue(SessionAgentIcons.isTemplate(.pi))
        XCTAssertNotNil(ChatableAgentSelectors.icon(for: .opencode))
        XCTAssertNotNil(ChatableAgentSelectors.icon(for: .pi))

        let sessionID = UUID()
        let openCodeResume = AgentCommands.resumeArguments(
            conversation: SavedAgentConversation(agent: .opencode, id: sessionID),
            directory: "/tmp/app",
            shell: "/bin/zsh",
            command: "opencode"
        )
        let openCodeScript = openCodeResume.last ?? ""
        XCTAssertTrue(openCodeScript.contains("opencode"))
        XCTAssertTrue(openCodeScript.contains("--session"))
        XCTAssertTrue(openCodeScript.contains(sessionID.uuidString.lowercased()))

        let piResume = AgentCommands.resumeArguments(
            conversation: SavedAgentConversation(agent: .pi, id: sessionID),
            directory: "/tmp/app",
            shell: "/bin/zsh",
            command: "pi"
        )
        let piScript = piResume.last ?? ""
        XCTAssertTrue(piScript.contains("pi"))
        XCTAssertTrue(piScript.contains("--session"))
        XCTAssertTrue(piScript.contains(sessionID.uuidString.lowercased()))
    }

    func testRemoteSessionResourcesBundleOpenCodeAndPiWrappers() throws {
        let files = try RemoteSessionResources.files()
        XCTAssertNotNil(files["bin/opencode"])
        XCTAssertNotNil(files["bin/pi"])
        for scriptKey in ["bin/cta", "bin/cto"] {
            let decoded = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(files[scriptKey])))
            let text = String(decoding: decoded, as: UTF8.self)
            XCTAssertTrue(text.contains("opencode"))
            XCTAssertTrue(text.contains("\"pi\""))
        }
    }

    // MARK: - CLI Command Construction (Local, POSIX SSH, Windows SSH)

    func testLocalArgumentsForOpenCodeAndPi() {
        let openCodeNew = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .opencode,
            prompt: "Analyse le dépôt",
            conversationID: nil,
            directory: "/tmp/repo",
            connection: nil,
            imagePaths: ["/tmp/shot.png"],
            model: "openai/gpt-6.1-sol",
            effort: "high"
        ))
        XCTAssertEqual(openCodeNew.arguments, [
            "run", "--format", "json", "--auto",
            "--model", "openai/gpt-6.1-sol#high",
            "--file", "/tmp/shot.png",
            "--", "Analyse le dépôt",
        ])
        XCTAssertNil(openCodeNew.stdinPrompt)

        let openCodeResume = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .opencode,
            prompt: "- Résume",
            conversationID: "ses_abc123",
            directory: "/tmp/repo",
            connection: nil,
            model: "openai/gpt-6.1-sol#medium",
            effort: "high"
        ))
        XCTAssertEqual(openCodeResume.arguments, [
            "run", "--format", "json", "--auto",
            "--session", "ses_abc123",
            "--model", "openai/gpt-6.1-sol#medium",
            "--", "- Résume",
        ])

        let piNew = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .pi,
            prompt: "Explique la capture",
            conversationID: nil,
            directory: "/tmp/repo",
            connection: nil,
            imagePaths: ["/tmp/a.png", "/tmp/b.jpg"],
            model: "anthropic/claude-sonnet-4-6",
            effort: "high"
        ))
        XCTAssertEqual(piNew.arguments, [
            "--mode", "json", "-p",
            "--model", "anthropic/claude-sonnet-4-6",
            "--thinking", "high",
            "--",
            "@/tmp/a.png", "@/tmp/b.jpg",
            "Explique la capture",
        ])
        XCTAssertNil(piNew.stdinPrompt)

        let piResume = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .pi,
            prompt: "- Suite",
            conversationID: "01a25803-a43b-75f9-b177-8b922481c4d3",
            directory: "/tmp/repo",
            connection: nil
        ))
        XCTAssertEqual(piResume.arguments, [
            "--mode", "json", "-p",
            "--session", "01a25803-a43b-75f9-b177-8b922481c4d3",
            "--",
            "- Suite",
        ])
    }

    func testRemotePOSIXAndWindowsCommandsIncludeOpenCodeAndPi() {
        let openCodeReq = ChatableTurnRequest(
            agent: .opencode,
            prompt: "Test",
            conversationID: "ses_remote_1",
            directory: "/home/ubuntu/app",
            connection: nil,
            model: "openai/gpt-6.1-sol",
            effort: "medium"
        )
        let posixOC = ChatableCLIClient.remoteCommand(for: openCodeReq)
        XCTAssertTrue(posixOC.contains("opencode"))
        XCTAssertTrue(posixOC.contains("ses_remote_1"))
        XCTAssertTrue(posixOC.contains(".opencode/bin"))

        let piReq = ChatableTurnRequest(
            agent: .pi,
            prompt: "Test",
            conversationID: "pi-sess-1",
            directory: "/home/ubuntu/app",
            connection: nil,
            model: "anthropic/claude-sonnet-4-6",
            effort: "high"
        )
        let posixPi = ChatableCLIClient.remoteCommand(for: piReq)
        XCTAssertTrue(posixPi.contains("pi-sess-1"))

        let winOCStdin = String(decoding: WindowsRemoteAgentSupport.remoteRunStdinData(for: openCodeReq, prompt: "Test"), as: UTF8.self)
        XCTAssertTrue(winOCStdin.contains(#""agent":"opencode""#))
        let winPiStdin = String(decoding: WindowsRemoteAgentSupport.remoteRunStdinData(for: piReq, prompt: "Test"), as: UTF8.self)
        XCTAssertTrue(winPiStdin.contains(#""agent":"pi""#))
        XCTAssertTrue(WindowsRemoteAgentSupport.workerScriptSource.contains("$agent -eq 'opencode'"))
        XCTAssertTrue(WindowsRemoteAgentSupport.workerScriptSource.contains("$agent -eq 'pi'"))
        XCTAssertFalse(WindowsRemoteAgentSupport.agentConfigCommand(for: .opencode).isEmpty)
        XCTAssertFalse(WindowsRemoteAgentSupport.agentConfigCommand(for: .pi).isEmpty)
    }

    // MARK: - NDJSON Stream Parsers

    func testOpenCodeStreamEventParsesSessionTextToolsUsageAndErrors() {
        let start = Data(#"{"type":"step_start","sessionID":"ses_101","part":{"type":"step-start","providerID":"openai","modelID":"gpt-6.1-sol"}}"#.utf8)
        XCTAssertEqual(OpenCodeStreamEvent.parseAll(line: start), [
            .session("ses_101"),
            .model("openai/gpt-6.1-sol"),
        ])

        let reasoning = Data(#"{"type":"reasoning","sessionID":"ses_101","part":{"type":"reasoning","text":"hmm"}}"#.utf8)
        XCTAssertEqual(OpenCodeStreamEvent.parseAll(line: reasoning), [
            .toolActivity("Réflexion…", log: nil, sessionID: "ses_101"),
        ])

        let text = Data(#"{"type":"text","sessionID":"ses_101","part":{"type":"text","text":"Bonjour depuis OpenCode."}}"#.utf8)
        XCTAssertEqual(OpenCodeStreamEvent.parseAll(line: text), [
            .text("Bonjour depuis OpenCode.", sessionID: "ses_101"),
        ])

        let toolRunning = Data(#"{"type":"tool_use","sessionID":"ses_101","part":{"type":"tool","tool":"read","state":{"status":"running","input":{"filePath":"/repo/Sources/App.swift"}}}}"#.utf8)
        XCTAssertEqual(OpenCodeStreamEvent.parseAll(line: toolRunning), [
            .toolActivity("Lecture de App.swift…", log: nil, sessionID: "ses_101"),
        ])

        let toolDone = Data(#"{"type":"tool_use","sessionID":"ses_101","part":{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"swift test"},"output":"Executed 12 tests"}}}"#.utf8)
        XCTAssertEqual(OpenCodeStreamEvent.parseAll(line: toolDone), [
            .toolActivity(nil, log: "Commande : swift test", sessionID: "ses_101"),
            .toolOutput("Executed 12 tests", sessionID: "ses_101"),
        ])

        let finish = Data(#"{"type":"step_finish","sessionID":"ses_101","part":{"type":"step-finish","reason":"stop","cost":0.015,"tokens":{"input":1200,"output":200,"reasoning":50,"cache":{"read":400,"write":100}}}}"#.utf8)
        let finishEvents = OpenCodeStreamEvent.parseAll(line: finish)
        XCTAssertEqual(finishEvents.count, 1)
        if case .stepFinish(let sid, let reason, let usage) = finishEvents[0] {
            XCTAssertEqual(sid, "ses_101")
            XCTAssertEqual(reason, "stop")
            XCTAssertEqual(usage?.inputTokens, 1200)
            XCTAssertEqual(usage?.outputTokens, 250)
            XCTAssertEqual(usage?.cachedInputTokens, 500)
            XCTAssertEqual(usage?.costUSD ?? 0, 0.015, accuracy: 0.0001)
        } else {
            XCTFail("Expected stepFinish")
        }

        let err = Data(#"{"type":"error","sessionID":"ses_101","error":{"name":"APIError","data":{"message":"Clé API invalide"}}}"#.utf8)
        XCTAssertEqual(OpenCodeStreamEvent.parseAll(line: err), [
            .error("Clé API invalide", sessionID: "ses_101"),
        ])
    }

    func testPiStreamEventParsesSessionDeltasToolsUsageRetriesAndErrors() {
        let session = Data(#"{"type":"session","version":3,"id":"01a25803-a43b-75f9-b177-8b922481c4d3","cwd":"/tmp/app"}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: session), [.session("01a25803-a43b-75f9-b177-8b922481c4d3")])

        let msgStart = Data(#"{"type":"message_start","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-6"}}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: msgStart), [.model("anthropic/claude-sonnet-4-6")])

        let delta = Data(#"{"type":"message_update","usage":{"input":500,"output":20,"cacheRead":100,"cacheWrite":0,"cost":{"total":0.005}},"assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Salut "}}"#.utf8)
        let deltaEvents = PiStreamEvent.parseAll(line: delta)
        XCTAssertEqual(deltaEvents.count, 2)
        if case .usage(let u) = deltaEvents[0] {
            XCTAssertEqual(u.inputTokens, 500)
            XCTAssertEqual(u.outputTokens, 20)
            XCTAssertEqual(u.cachedInputTokens, 100)
            XCTAssertEqual(u.costUSD ?? 0, 0.005, accuracy: 0.0001)
        } else {
            XCTFail("Expected usage")
        }
        XCTAssertEqual(deltaEvents[1], .textDelta("Salut "))

        let thinking = Data(#"{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"..."}}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: thinking), [.toolActivity("Réflexion…", log: nil)])

        let toolStart = Data(#"{"type":"tool_execution_start","toolCallId":"c1","toolName":"edit","args":{"path":"/repo/Sources/Main.swift"}}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: toolStart), [.toolActivity("Modification de Main.swift…", log: "Modification de Main.swift")])

        let toolUpdate = Data(#"{"type":"tool_execution_update","toolCallId":"c1","toolName":"bash","partialResult":{"content":[{"type":"text","text":"line 1\nline 2"}]}}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: toolUpdate), [.toolOutput("line 1\nline 2")])

        let toolEnd = Data(#"{"type":"tool_execution_end","toolCallId":"c1","toolName":"bash","result":{"content":[{"type":"text","text":"OK"}]},"isError":false}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: toolEnd), [.toolActivity(nil, log: nil), .toolOutput("OK")])

        let msgEnd = Data(#"{"type":"message_end","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-6","content":[{"type":"text","text":"Réponse finale."}],"stopReason":"stop"}}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: msgEnd), [
            .model("anthropic/claude-sonnet-4-6"),
            .assistantText("Réponse finale.", usage: nil),
        ])

        let msgErr = Data(#"{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"Rate limit exceeded"}}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: msgErr), [.error("Rate limit exceeded")])

        let retryFail = Data(#"{"type":"auto_retry_end","success":false,"finalError":"529 overloaded"}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: retryFail), [.error("529 overloaded")])

        let settled = Data(#"{"type":"agent_settled","aborted":false}"#.utf8)
        XCTAssertEqual(PiStreamEvent.parseAll(line: settled), [.completed])
    }

    // MARK: - Live Stub Process Streaming & Session Resume

    func testLocalCLIClientStreamsAndResumesOpenCodeAndPi() throws {
        let dir = try makeTempDir()
        let argsLogOC = dir.appendingPathComponent("oc-args.txt")
        let argsLogPi = dir.appendingPathComponent("pi-args.txt")

        let stubOC = dir.appendingPathComponent("fake-opencode")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "\(argsLogOC.path)"
        echo '{"type":"step_start","sessionID":"ses_stub_42","part":{"type":"step-start","providerID":"openai","modelID":"gpt-6.1-sol"}}'
        echo '{"type":"tool_use","sessionID":"ses_stub_42","part":{"type":"tool","tool":"read","state":{"status":"completed","input":{"filePath":"/tmp/a.swift"},"output":"let x = 1"}}}'
        echo '{"type":"text","sessionID":"ses_stub_42","part":{"type":"text","text":"Réponse OpenCode."}}'
        echo '{"type":"step_finish","sessionID":"ses_stub_42","part":{"type":"step-finish","reason":"stop","cost":0.01,"tokens":{"input":100,"output":25,"cache":{"read":10,"write":0}}}}'
        """.write(to: stubOC, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubOC.path)

        let stubPi = dir.appendingPathComponent("fake-pi")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "\(argsLogPi.path)"
        echo '{"type":"session","version":3,"id":"11111111-2222-3333-4444-555555555555","cwd":"\(dir.path)"}'
        echo '{"type":"message_start","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-6"}}'
        echo '{"type":"tool_execution_start","toolCallId":"t1","toolName":"bash","args":{"command":"ls"}}'
        echo '{"type":"tool_execution_end","toolCallId":"t1","toolName":"bash","result":{"content":[{"type":"text","text":"README.md"}]},"isError":false}'
        echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Réponse "}}'
        echo '{"type":"message_update","usage":{"input":200,"output":40,"cacheRead":0,"cacheWrite":0,"cost":{"total":0.02}},"assistantMessageEvent":{"type":"text_delta","contentIndex":0,"delta":"Pi."}}'
        echo '{"type":"agent_settled","aborted":false}'
        """.write(to: stubPi, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubPi.path)

        let client = ChatableCLIClient(resolveExecutable: { agent in
            switch agent {
            case .opencode: return stubOC
            case .pi: return stubPi
            default: return nil
            }
        })

        // OpenCode turn 1 + resume turn 2
        let ocExp1 = expectation(description: "opencode turn 1")
        let ocBox = StreamBox()
        _ = client.runTurn(
            ChatableTurnRequest(agent: .opencode, prompt: "Bonjour", conversationID: nil, directory: dir.path, connection: nil, model: "openai/gpt-6.1-sol", effort: "high"),
            onUpdate: { ocBox.append($0) },
            onComplete: { outcome in
                ocBox.setOutcome(outcome)
                ocExp1.fulfill()
            }
        )
        wait(for: [ocExp1], timeout: 5)
        if case .success(let res) = ocBox.outcome {
            XCTAssertEqual(res.conversationID, "ses_stub_42")
            XCTAssertEqual(res.responseText, "Réponse OpenCode.")
            XCTAssertEqual(res.usage?.inputTokens, 100)
            XCTAssertEqual(res.usage?.outputTokens, 25)
        } else {
            XCTFail("Expected OpenCode success, got \(String(describing: ocBox.outcome))")
        }
        XCTAssertTrue(ocBox.updates.contains(.model("openai/gpt-6.1-sol")))
        XCTAssertTrue(ocBox.updates.contains(.activityLog("Lecture de a.swift")))

        let ocExp2 = expectation(description: "opencode resume")
        _ = client.runTurn(
            ChatableTurnRequest(agent: .opencode, prompt: "Suite", conversationID: "ses_stub_42", directory: dir.path, connection: nil),
            onUpdate: { _ in },
            onComplete: { _ in ocExp2.fulfill() }
        )
        wait(for: [ocExp2], timeout: 5)
        let ocLoggedArgs = try String(contentsOf: argsLogOC, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertTrue(ocLoggedArgs.contains("--session"))
        XCTAssertTrue(ocLoggedArgs.contains("ses_stub_42"))

        // Pi turn 1 + resume turn 2
        let piExp1 = expectation(description: "pi turn 1")
        let piBox = StreamBox()
        _ = client.runTurn(
            ChatableTurnRequest(agent: .pi, prompt: "Bonjour", conversationID: nil, directory: dir.path, connection: nil, model: "anthropic/claude-sonnet-4-6", effort: "medium"),
            onUpdate: { piBox.append($0) },
            onComplete: { outcome in
                piBox.setOutcome(outcome)
                piExp1.fulfill()
            }
        )
        wait(for: [piExp1], timeout: 5)
        if case .success(let res) = piBox.outcome {
            XCTAssertEqual(res.conversationID, "11111111-2222-3333-4444-555555555555")
            XCTAssertEqual(res.responseText, "Réponse Pi.")
            XCTAssertEqual(res.usage?.inputTokens, 200)
            XCTAssertEqual(res.usage?.outputTokens, 40)
        } else {
            XCTFail("Expected Pi success, got \(String(describing: piBox.outcome))")
        }
        XCTAssertTrue(piBox.updates.contains(.model("anthropic/claude-sonnet-4-6")))
        XCTAssertTrue(piBox.updates.contains(.activityLog("Commande : ls")))

        let piExp2 = expectation(description: "pi resume")
        _ = client.runTurn(
            ChatableTurnRequest(agent: .pi, prompt: "Suite", conversationID: "11111111-2222-3333-4444-555555555555", directory: dir.path, connection: nil),
            onUpdate: { _ in },
            onComplete: { _ in piExp2.fulfill() }
        )
        wait(for: [piExp2], timeout: 5)
        let piLoggedArgs = try String(contentsOf: argsLogPi, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertTrue(piLoggedArgs.contains("--session"))
        XCTAssertTrue(piLoggedArgs.contains("11111111-2222-3333-4444-555555555555"))
    }

    // MARK: - Config, Model Discovery, Availability & MCP

    func testConfigAndModelParsingForOpenCodeAndPi() throws {
        let home = try makeTempDir()
        let ocDir = home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
        try """
        {
          // JSONC comment with https://example.com/url
          "model": "openai/gpt-6.1-sol#high",
          "providers": {
            "local-desktop": {
              "models": {
                "flint": { "name": "Flint INT4" },
              }
            }
          },
        }
        """.write(to: ocDir.appendingPathComponent("opencode.jsonc"), atomically: true, encoding: .utf8)

        let ocSnap = ChatableAgentConfigResolver.loadLocal(for: .opencode, home: home, includeCLIDiscovery: false)
        XCTAssertEqual(ocSnap.configuredModel, "openai/gpt-6.1-sol")
        XCTAssertEqual(ocSnap.configuredEffort, "high")
        XCTAssertTrue(ocSnap.availableModels.contains(where: { $0.id == "local-desktop/flint" }))
        XCTAssertTrue(ocSnap.availableModels.contains(where: { $0.id == "openai/gpt-6.1-sol" }))

        let ocModels = ChatableAgentConfigResolver.parseOpenCodeModelsOutput("""
        openai/gpt-6.1-sol
        mistral/mistral-large-latest
        local-desktop/flint
        openai/gpt-6.1-sol
        """)
        XCTAssertEqual(ocModels.map(\.id), ["openai/gpt-6.1-sol", "mistral/mistral-large-latest", "local-desktop/flint"])

        let piDir = home.appendingPathComponent(".pi/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)
        try """
        {
          "defaultProvider": "llama-local",
          "defaultModel": "qwen4-35b-a3b-q8",
          "defaultThinkingLevel": "medium"
        }
        """.write(to: piDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        try """
        {
          "providers": {
            "llama-local": {
              "models": [
                { "id": "qwen4-35b-a3b-q8", "reasoning": true },
                { "id": "fast-chat", "reasoning": false }
              ]
            }
          }
        }
        """.write(to: piDir.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)

        let piSnap = ChatableAgentConfigResolver.loadLocal(for: .pi, home: home, includeCLIDiscovery: false)
        XCTAssertEqual(piSnap.configuredModel, "llama-local/qwen4-35b-a3b-q8")
        XCTAssertEqual(piSnap.configuredEffort, "medium")
        XCTAssertEqual(piSnap.availableModels.first(where: { $0.id == "llama-local/fast-chat" })?.efforts, [])

        let piModels = ChatableAgentConfigResolver.parsePiModelsOutput("""
        provider     model                       context  max-out  thinking  images
        anthropic    claude-sonnet-4-6           1M       128K     yes       yes
        openai       gpt-4o-mini                 128K     16K      no        yes
        """)
        XCTAssertEqual(piModels.map(\.id), ["anthropic/claude-sonnet-4-6", "openai/gpt-4o-mini"])
        XCTAssertNil(piModels[0].efforts)
        XCTAssertEqual(piModels[1].efforts, [])

        XCTAssertEqual(
            ChatableAgentConfigResolver.parsePiModelsOutput("No models available. Use /login to log into a provider."),
            []
        )
    }

    func testAvailabilityDetectionForOpenCodeAndPi() {
        XCTAssertFalse(ChatableAgentAvailability.saysSignedOut(.opencode, output: "openai/gpt-6.1-sol\n", status: 0))
        XCTAssertTrue(ChatableAgentAvailability.saysSignedOut(.opencode, output: "Error: unauthenticated", status: 1))
        XCTAssertFalse(ChatableAgentAvailability.saysSignedOut(.pi, output: "provider model\nanthropic claude-sonnet-4-6\n", status: 0))
        XCTAssertTrue(ChatableAgentAvailability.saysSignedOut(.pi, output: "No models available. Use /login to log into a provider.", status: 0))

        let remoteJSON = Data(#"{"agy":[0,"m\tM"],"claude":[0,"{\"loggedIn\":true}"],"codex":[0,"Logged in"],"opencode":null,"pi":[0,"No models available. Use /login"]}"#.utf8)
        let unavailable = ChatableAgentAvailability.parseRemote(remoteJSON)
        XCTAssertEqual(unavailable, [.opencode, .pi])
    }

    func testMCPInspectorReadsOpenCodeAndPiWithoutSecrets() throws {
        let home = try makeTempDir()
        let ocDir = home.appendingPathComponent(".config/opencode", isDirectory: true)
        let piDir = home.appendingPathComponent(".pi/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)

        try """
        {
          "mcp": {
            "servers": {
              "local-macos": {
                "type": "remote",
                "url": "http://127.0.0.1:11502/mcp?api_key=SECRET123",
                "headers": { "Authorization": "Bearer TOP_SECRET" },
                "disabled": false
              },
              "local-tools": {
                "type": "local",
                "command": ["npx", "-y", "@example/mcp-tools"],
                "environment": { "TOKEN": "HIDDEN" },
                "disabled": true
              }
            }
          }
        }
        """.write(to: ocDir.appendingPathComponent("opencode.jsonc"), atomically: true, encoding: .utf8)

        try """
        {
          "mcpServers": {
            "docs": {
              "url": "https://docs.example.com/mcp",
              "headers": { "Authorization": "Bearer SECRET_PI" }
            }
          }
        }
        """.write(to: piDir.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)

        let context = MCPInspectionContext(ctoRuntime: .opencode, workersMode: .dynamic([.opencode, .pi]))
        let snapshot = MCPServerInspector.inspect(home: home, context: context)
        let ocEntries = snapshot.servers.filter { $0.runtime == .opencode }
        let piEntries = snapshot.servers.filter { $0.runtime == .pi }
        XCTAssertEqual(ocEntries.count, 2)
        XCTAssertEqual(ocEntries.first(where: { $0.name == "local-macos" })?.targetSummary, "http://127.0.0.1:11502/mcp")
        XCTAssertEqual(ocEntries.first(where: { $0.name == "local-tools" })?.isEnabled, false)
        XCTAssertEqual(ocEntries.first(where: { $0.name == "local-macos" })?.scopes, [.cto, .workers])
        XCTAssertEqual(piEntries.count, 1)
        XCTAssertEqual(piEntries[0].name, "docs")
        XCTAssertEqual(piEntries[0].scopes, [.workers])
        XCTAssertFalse(snapshot.servers.map(\.targetSummary).joined().contains("SECRET"))
    }

    func testSessionModelStoreAndWorkerModelNameForOpenCodeAndPi() throws {
        let home = try makeTempDir()
        // OpenCode SQLite DB
        let ocDataDir = home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: ocDataDir, withIntermediateDirectories: true)
        let dbURL = ocDataDir.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let createSQL = """
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, time_created INTEGER NOT NULL, data TEXT NOT NULL);
        INSERT INTO message VALUES ('m1', 'ses_42', 100, '{"role":"assistant","providerID":"openai","modelID":"gpt-6.1-sol","variant":"high"}');
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        // Pi JSONL session
        let piSessionDir = home.appendingPathComponent(".pi/agent/sessions/--tmp-app--", isDirectory: true)
        try FileManager.default.createDirectory(at: piSessionDir, withIntermediateDirectories: true)
        let piID = "01a25803-a43b-75f9-b177-8b922481c4d3"
        try """
        {"type":"session","version":3,"id":"\(piID)","cwd":"/tmp/app"}
        {"type":"thinking_level_change","id":"t1","thinkingLevel":"high"}
        {"type":"message","id":"m1","message":{"role":"assistant","provider":"anthropic","model":"claude-sonnet-4-6"}}
        """.write(to: piSessionDir.appendingPathComponent("2026-12-29_\(piID).jsonl"), atomically: true, encoding: .utf8)

        let store = AgentSessionModelStore(home: home)
        XCTAssertEqual(store.lastUse(agent: .opencode, conversationID: "ses_42"), AgentModelUse(model: "openai/gpt-6.1-sol", effort: "high"))
        XCTAssertEqual(store.lastUse(agent: .pi, conversationID: piID), AgentModelUse(model: "anthropic/claude-sonnet-4-6", effort: "high"))

        let ocName = CTOWorkerModelName("openai/gpt-6.1-sol#high", agent: .opencode)
        XCTAssertEqual(ocName.name, "GPT-6.1-Sol")
        XCTAssertEqual(ocName.effort, "high")

        let piName = CTOWorkerModelName("anthropic/claude-sonnet-4-6", agent: .pi)
        XCTAssertEqual(piName.name, "Claude Sonnet 4.6")
        XCTAssertNil(piName.effort)
    }

    // MARK: - Persistence, Grid Choices, Control Tools & CTO Workers

    func testPersistenceAndGridChoiceRoundTripForOpenCodeAndPi() throws {
        var tab = ChatableTabState(directory: "/tmp/proj", agent: .opencode, mode: .cto)
        tab.setConversationID("ses_99", for: .opencode)
        tab.setConversationID("11111111-2222-3333-4444-555555555555", for: .pi)
        tab.setModelOverride("openai/gpt-6.1-sol", for: .opencode)
        tab.setEffortOverride("high", for: .opencode)
        tab.setModelOverride("anthropic/claude-sonnet-4-6", for: .pi)
        tab.setEffortOverride("xhigh", for: .pi)

        let decoded = try JSONDecoder().decode(ChatableTabState.self, from: JSONEncoder().encode(tab))
        XCTAssertEqual(decoded, tab)
        XCTAssertEqual(decoded.conversationID(for: .opencode), "ses_99")
        XCTAssertEqual(decoded.modelOverride(for: .pi), "anthropic/claude-sonnet-4-6")

        let ocGrid = ChatableAgentSelectors.gridValue(.opencode, "openai/gpt-6.1-sol")
        let ocChoice = ChatableAgentSelectors.gridChoice(ocGrid)
        XCTAssertEqual(ocChoice?.agent, .opencode)
        XCTAssertEqual(ocChoice?.model, "openai/gpt-6.1-sol")

        let piGrid = ChatableAgentSelectors.gridValue(.pi, "anthropic/claude-sonnet-4-6")
        let piChoice = ChatableAgentSelectors.gridChoice(piGrid)
        XCTAssertEqual(piChoice?.agent, .pi)
        XCTAssertEqual(piChoice?.model, "anthropic/claude-sonnet-4-6")

        XCTAssertNoThrow(try ControlTools.validate("mimpli_chatable_open", arguments: ["agent": "opencode"]))
        XCTAssertNoThrow(try ControlTools.validate("mimpli_chatable_open", arguments: ["agent": "pi"]))
        XCTAssertNoThrow(try ControlTools.validate("mimpli_cto_worker_spawn", arguments: [
            "tab_id": UUID().uuidString,
            "prompt": "Test",
            "agent": "opencode",
        ]))
        XCTAssertNoThrow(try ControlTools.validate("mimpli_cto_worker_spawn", arguments: [
            "tab_id": UUID().uuidString,
            "prompt": "Test",
            "agent": "pi",
        ]))
    }

    @MainActor
    func testControlAndCTOWorkersSupportOpenCodeAndPiEndToEnd() async throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)

        let client = StubCTOWorkerClient()
        let view = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .opencode, mode: .cto),
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("cto.json")),
            agentClient: client
        )
        view.inspectAgentAvailability = { _ in [] }

        let ocWorker = try view.ctoSpawnWorker(.init(
            name: "Audit OpenCode",
            path: "app",
            prompt: "Vérifie le build",
            agent: .opencode,
            model: "openai/gpt-6.1-sol",
            effort: "high"
        ))
        XCTAssertEqual(ocWorker.agent, .opencode)
        XCTAssertEqual(client.requests.count, 1)
        XCTAssertEqual(client.requests[0].agent, .opencode)
        XCTAssertEqual(client.requests[0].model, "openai/gpt-6.1-sol")
        XCTAssertEqual(client.requests[0].effort, "high")
        client.complete(0, conversationID: "ses_oc_worker", text: "Build vert.")

        let piWorker = try view.ctoSpawnWorker(.init(
            name: "Tests Pi",
            path: "app",
            prompt: "Lance les tests",
            agent: .pi,
            model: "anthropic/claude-sonnet-4-6",
            effort: "medium"
        ))
        XCTAssertEqual(piWorker.agent, .pi)
        XCTAssertEqual(client.requests.count, 2)
        XCTAssertEqual(client.requests[1].agent, .pi)
        client.complete(1, conversationID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", text: "Tous les tests passent.")

        // Settle main queue completions then resume both workers
        try await Task.sleep(nanoseconds: 150_000_000)
        _ = try view.ctoSendToWorker(id: ocWorker.id, prompt: "Ajoute un test")
        _ = try view.ctoSendToWorker(id: piWorker.id, prompt: "Vérifie la couverture")
        XCTAssertEqual(client.requests.count, 4)
        XCTAssertEqual(client.requests[2].conversationID, "ses_oc_worker")
        XCTAssertEqual(client.requests[3].conversationID, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        view.stopAllWorkers()

        // Verify WorkspaceController control tools open Chatable tabs with opencode & pi
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = controller
        controller.loadProjects()

        let session = try await controller.performControl("mimpli_session_create", arguments: ["name": "Agents"])
        let paneID = try XCTUnwrap(session["pane_id"] as? String)
        let openOC = try await controller.performControl("mimpli_chatable_open", arguments: [
            "pane_id": paneID, "directory": root.path, "agent": "opencode",
        ])
        XCTAssertEqual(openOC["agent"] as? String, "opencode")

        let openPi = try await controller.performControl("mimpli_chatable_open", arguments: [
            "pane_id": paneID, "directory": root.path, "agent": "pi",
        ])
        XCTAssertEqual(openPi["agent"] as? String, "pi")
        controller.stopAll()
    }

    // MARK: - Light & Dark UI Snapshots

    @MainActor
    func testRenderOpenCodeAndPiSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"], !directory.isEmpty else {
            throw XCTSkip("Définir CTO_SNAPSHOT_DIR pour générer les captures OpenCode & Pi")
        }
        _ = NSApplication.shared
        let root = try makeTempDir()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)

        let agySnap = ChatableAgentConfigSnapshot(
            agent: .agy, configuredModel: "gemini-4-neon-high", configuredEffort: "high",
            availableModels: ChatableAgentConfigResolver.parseAgyModelsOutput(
                "gemini-4-neon-low\tGemini Neon (Low)\ngemini-4-neon-high\tGemini Neon (High)"
            ),
            availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: .agy)
        )
        let claudeSnap = ChatableAgentConfigResolver.loadLocal(for: .claude, home: URL(fileURLWithPath: "/nonexistent"))
        let codexSnap = ChatableAgentConfigSnapshot(
            agent: .codex, configuredModel: "gpt-6.2-sol", configuredEffort: "medium",
            availableModels: [.init(id: "gpt-6.2-sol", label: "GPT-6.2-Sol", efforts: ["low", "medium", "high"])],
            availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: .codex)
        )
        let openCodeSnap = ChatableAgentConfigSnapshot(
            agent: .opencode, configuredModel: "openai/gpt-6.1-sol", configuredEffort: "high",
            availableModels: [
                .init(id: "openai/gpt-6.1-sol", label: "openai/gpt-6.1-sol"),
                .init(id: "local-desktop/flint", label: "local-desktop/flint"),
            ],
            availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: .opencode)
        )
        let piSnap = ChatableAgentConfigSnapshot(
            agent: .pi, configuredModel: "anthropic/claude-sonnet-4-6", configuredEffort: "medium",
            availableModels: [
                .init(id: "anthropic/claude-sonnet-4-6", label: "anthropic/claude-sonnet-4-6"),
                .init(id: "llama-local/qwen4-35b-a3b-q8", label: "llama-local/qwen4-35b-a3b-q8"),
            ],
            availableEfforts: ChatableAgentConfigResolver.defaultEfforts(for: .pi)
        )
        let catalog: [SessionAgent: ChatableAgentConfigSnapshot] = [
            .agy: agySnap, .claude: claudeSnap, .codex: codexSnap, .opencode: openCodeSnap, .pi: piSnap,
        ]

        for (themeName, appearanceName) in [("clair", NSAppearance.Name.aqua), ("sombre", NSAppearance.Name.darkAqua)] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 560),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearanceName)
            NSApp.appearance = window.appearance

            func write(_ view: NSView, _ filename: String, size: NSSize? = nil) throws {
                window.contentView = view
                window.setContentSize(size ?? view.fittingSize)
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("opencode-pi-\(filename)-\(themeName).png")
                )
                window.contentView = nil
            }

            // 1. Direct Chatable empty state showing all 5 agent chips (AGY, Claude, Codex, OpenCode, Pi) + OpenCode selected in header
            let directView = ChatableView(
                state: ChatableTabState(directory: root.path, agent: .opencode, mode: .direct),
                connection: nil,
                transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("direct-\(themeName).json")),
                agentClient: StubCTOWorkerClient()
            )
            directView.inspectAgentAvailability = { _ in [] }
            catalog.values.forEach(directView.applyConfigSnapshot)
            try write(directView, "chatable-direct", size: NSSize(width: 900, height: 480))

            // 2. CTO Settings popover with Pi orchestrator + dynamic worker grid using OpenCode & Pi
            let ctoClient = StubCTOWorkerClient()
            var dynamicSettings = CTOWorkerSettings(agent: .opencode, isDynamic: true)
            dynamicSettings.setProfile(agent: .opencode, model: "local-desktop/flint", effort: "low", for: .simple, orchestrator: .pi, snapshots: catalog)
            dynamicSettings.setProfile(agent: .pi, model: "anthropic/claude-sonnet-4-6", effort: "medium", for: .standard, orchestrator: .pi, snapshots: catalog)
            dynamicSettings.setProfile(agent: .opencode, model: "openai/gpt-6.1-sol", effort: "high", for: .complex, orchestrator: .pi, snapshots: catalog)

            let ctoView = ChatableView(
                state: ChatableTabState(directory: root.path, agent: .pi, mode: .cto, ctoWorkerSettings: dynamicSettings),
                connection: nil,
                transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("cto-\(themeName).json")),
                agentClient: ctoClient
            )
            ctoView.inspectAgentAvailability = { _ in [] }
            catalog.values.forEach(ctoView.applyConfigSnapshot)
            try write(ctoView.makeCTOSettingsController().view, "cto-settings")

            // 3. CTO tab with active OpenCode and Pi workers
            _ = try ctoView.ctoSpawnWorker(.init(name: "Audit OpenCode", path: "app", prompt: "Vérifie le routeur", agent: .opencode, model: "openai/gpt-6.1-sol", effort: "high"))
            _ = try ctoView.ctoSpawnWorker(.init(name: "Tests Pi", path: "app", prompt: "Exécute la suite", agent: .pi, model: "anthropic/claude-sonnet-4-6", effort: "medium"))
            ctoClient.emit(0, .activity("Lecture de Router.swift…"))
            ctoClient.emit(1, .activity("Commande : swift test"))
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            try write(ctoView, "cto-workers", size: NSSize(width: 920, height: 520))
        }
        NSApp.appearance = nil
    }
}

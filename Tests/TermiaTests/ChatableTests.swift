import AppKit
import XCTest
import TerminalCore
import MimpliControlCore
@testable import Termia
@testable import ChatableModule

private final class FakeChatableTurnHandle: ChatableTurnHandle {
    var cancelled = false
    func cancel() { cancelled = true }
}

private final class FakeChatableAgentClient: ChatableAgentRunning {
    var requests: [ChatableTurnRequest] = []
    var streamedUpdates: [[ChatableStreamUpdate]] = []
    var outcomes: [ChatableTurnOutcome] = []

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let index = requests.count
        requests.append(request)
        let handle = FakeChatableTurnHandle()
        let updates = index < streamedUpdates.count ? streamedUpdates[index] : []
        let outcome = index < outcomes.count
            ? outcomes[index]
            : .success(ChatableTurnResult(conversationID: "conv-\(request.agent.rawValue)-\(index)", responseText: "Done"))

        DispatchQueue.global(qos: .userInitiated).async {
            for update in updates {
                if handle.cancelled {
                    onComplete(.cancelled)
                    return
                }
                onUpdate(update)
            }
            if handle.cancelled {
                onComplete(.cancelled)
                return
            }
            onComplete(outcome)
        }
        return handle
    }
}

final class ChatableTests: XCTestCase {
    func testClaudeStreamEventParsesSessionDeltasToolsAndResult() {
        let sysLine = Data(#"{"type":"system","subtype":"init","session_id":"sid-123"}"#.utf8)
        XCTAssertEqual(ClaudeStreamEvent.parse(line: sysLine), .session("sid-123"))

        let deltaLine = Data(#"{"type":"stream_event","session_id":"sid-123","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Bonjour"}}}"#.utf8)
        XCTAssertEqual(ClaudeStreamEvent.parse(line: deltaLine), .textDelta("Bonjour", sessionID: "sid-123"))

        let toolLine = Data(#"{"type":"assistant","session_id":"sid-123","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/tmp/App.swift"}}]}}"#.utf8)
        XCTAssertEqual(
            ClaudeStreamEvent.parse(line: toolLine),
            .toolActivity("Lecture de App.swift…", log: "Lecture de App.swift…", sessionID: "sid-123")
        )

        let okLine = Data(#"{"type":"result","is_error":false,"result":"Terminé","session_id":"sid-123"}"#.utf8)
        XCTAssertEqual(
            ClaudeStreamEvent.parse(line: okLine),
            .result(sessionID: "sid-123", isError: false, text: "Terminé", error: nil, usage: nil)
        )

        let errLine = Data(#"{"type":"result","is_error":true,"result":"Auth requise","session_id":"sid-123"}"#.utf8)
        XCTAssertEqual(
            ClaudeStreamEvent.parse(line: errLine),
            .result(sessionID: "sid-123", isError: true, text: "Auth requise", error: "Auth requise", usage: nil)
        )
    }

    func testCodexStreamEventParsesThreadToolsMessagesAndFailures() {
        let startLine = Data(#"{"type":"thread.started","thread_id":"thr-456"}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: startLine), .threadStarted("thr-456"))

        let cmdStart = Data(#"{"type":"item.started","item":{"id":"i1","type":"command_execution","command":"swift test"}}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: cmdStart), .toolActivity("Commande : swift test", log: nil))

        let cmdDone = Data(#"{"type":"item.completed","item":{"id":"i1","type":"command_execution","command":"swift test"}}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: cmdDone), .toolActivity(nil, log: "Commande : swift test"))

        let fileDone = Data(#"{"type":"item.completed","item":{"id":"i2","type":"file_change","changes":[{"path":"/repo/Sources/Foo.swift"}]}}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: fileDone), .toolActivity(nil, log: "Modification de Foo.swift"))

        let msgLine = Data(#"{"type":"item.completed","item":{"id":"i3","type":"agent_message","text":"Tout est vert."}}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: msgLine), .text("Tout est vert."))

        let doneLine = Data(#"{"type":"turn.completed"}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: doneLine), .turnCompleted(usage: nil))

        let failLine = Data(#"{"type":"turn.failed","error":{"message":"Quota dépassé"}}"#.utf8)
        XCTAssertEqual(CodexStreamEvent.parse(line: failLine), .turnFailed("Quota dépassé"))
    }

    func testCLIClientBuildsLocalAndRemoteArgumentsForAllAgents() {
        let agyNew = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .agy, prompt: "Salut", conversationID: nil, directory: "/tmp/app", connection: nil
        ))
        XCTAssertEqual(agyNew.arguments, ["--output-format", "stream-json", "-p", "Salut"])
        XCTAssertNil(agyNew.stdinPrompt)

        let agyResume = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .agy, prompt: "Suite", conversationID: "cid-1", directory: "/tmp/app", connection: nil
        ))
        XCTAssertEqual(agyResume.arguments, ["--output-format", "stream-json", "--conversation", "cid-1", "-p", "Suite"])

        let claudeResume = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .claude, prompt: "Suite", conversationID: "sid-2", directory: "/tmp/app", connection: nil
        ))
        XCTAssertEqual(
            claudeResume.arguments,
            ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--resume", "sid-2", "--", "Suite"]
        )

        let codexNew = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .codex, prompt: "Check", conversationID: nil, directory: "/tmp/app", connection: nil
        ))
        XCTAssertEqual(codexNew.arguments, ["exec", "--json", "--skip-git-repo-check", "-C", "/tmp/app", "-"])
        XCTAssertEqual(codexNew.stdinPrompt, "Check")

        let codexResume = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .codex, prompt: "Again", conversationID: "thr-3", directory: "/tmp/app", connection: nil
        ))
        XCTAssertEqual(codexResume.arguments, ["exec", "resume", "thr-3", "--json", "--skip-git-repo-check", "-"])
        XCTAssertEqual(codexResume.stdinPrompt, "Again")

        let remoteCmd = ChatableCLIClient.remoteCommand(for: ChatableTurnRequest(
            agent: .agy, prompt: "Hi", conversationID: "cid-remote", directory: "/Users/radis/Projets/mimpli", connection: nil
        ))
        XCTAssertTrue(remoteCmd.contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE"))
        XCTAssertTrue(remoteCmd.contains("/Users/radis/Projets/mimpli"))
        XCTAssertTrue(remoteCmd.contains("cid-remote"))
    }

    func testOSC7503EmitsDecodedChatableCommandPayload() throws {
        let terminal = Terminal()
        var received: [String] = []
        terminal.onChatableOpen = { received.append($0) }

        let json = #"{"cwd":"/Users/radis/Projets/formable","agent":"claude","prompt":"Analyse","split":true}"#
        let b64 = Data(json.utf8).base64EncodedString()
        _ = terminal.feed(Array("\u{1b}]7503;\(b64)\u{07}".utf8))

        XCTAssertEqual(received.count, 1)
        let payload = try XCTUnwrap(ChatableCommandPayload.decode(from: received[0]))
        XCTAssertEqual(payload.resolvedDirectory, "/Users/radis/Projets/formable")
        XCTAssertEqual(payload.resolvedAgent, .claude)
        XCTAssertEqual(payload.resolvedPrompt, "Analyse")
        XCTAssertEqual(payload.split, true)
    }

    func testRemoteSessionResourcesBundleCtaCommand() throws {
        let files = try RemoteSessionResources.files()
        let encoded = try XCTUnwrap(files["bin/cta"])
        let decoded = try XCTUnwrap(Data(base64Encoded: encoded))
        let script = String(decoding: decoded, as: UTF8.self)
        XCTAssertTrue(script.contains("7503;"))
        XCTAssertTrue(script.contains("TMUX"))
    }

    func testChatableViewStreamsUpdatesSwitchesAgentsAndPersistsTranscript() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("tab.json")
        let transcriptStore = ChatableTranscriptStore(url: storeURL)
        let initialState = ChatableTabState(directory: tempDir.path, agent: .agy)
        let view = ChatableView(state: initialState, connection: nil, transcriptStore: transcriptStore)
        let fake = FakeChatableAgentClient()
        fake.streamedUpdates = [[
            .conversationID("agy-conv-1"),
            .activity("Lecture de main.swift…"),
            .activityLog("Lecture de main.swift…"),
            .textDelta("Voici "),
            .textDelta("la réponse."),
        ]]
        fake.outcomes = [.success(ChatableTurnResult(conversationID: "agy-conv-1", responseText: "Voici la réponse."))]
        view.agentClient = fake

        var updatedStates: [ChatableTabState] = []
        view.onStateChanged = { updatedStates.append($0) }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 520),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.hasAmbiguousLayout)

        let finished = expectation(description: "Chatable turn completes")
        view.submit(prompt: "Explique ce dossier")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if !view.isRunning { finished.fulfill() }
        }
        wait(for: [finished], timeout: 2.0)

        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(fake.requests[0].agent, .agy)
        XCTAssertEqual(fake.requests[0].directory, tempDir.path)
        XCTAssertEqual(view.state.conversationID(for: .agy), "agy-conv-1")
        XCTAssertEqual(view.transcript.messages.count, 2)
        XCTAssertEqual(view.transcript.messages[1].text, "Voici la réponse.")
        XCTAssertEqual(view.transcript.messages[1].activities, ["Lecture de main.swift…"])
        XCTAssertFalse(updatedStates.isEmpty)

        // Switching agent keeps AGY's conversation ID intact and targets Claude on the next turn.
        view.selectAgent(.claude)
        XCTAssertEqual(view.state.agent, .claude)
        XCTAssertEqual(view.state.conversationID(for: .agy), "agy-conv-1")
        XCTAssertNil(view.state.conversationID(for: .claude))

        // Reloading from disk preserves the transcript.
        let reloaded = transcriptStore.load()
        XCTAssertEqual(reloaded.messages.count, 2)
        XCTAssertEqual(reloaded.messages[1].text, "Voici la réponse.")

        // Verify chatbot column geometry: full width up to 820pt, compact vertical stacking (no stretched gaps).
        window.setContentSize(NSSize(width: 960, height: 680))
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.hasAmbiguousLayout)
        let scroll = try XCTUnwrap(view.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let docView = try XCTUnwrap(scroll.documentView)
        let stack = try XCTUnwrap(docView.subviews.first { $0 is NSStackView } as? NSStackView)
        XCTAssertEqual(stack.frame.width, 820, accuracy: 2, "Transcript column should expand to full 820pt chatbot width")
        XCTAssertLessThan(docView.frame.height, 300, "Two short messages should stack compactly without stretching to viewport height")
    }

    func testLoadedMarkdownAssistantMessagesRenderVisibleGlyphsInDarkModeWithoutTextKit2Fallback() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("loaded.json")
        let transcriptStore = ChatableTranscriptStore(url: storeURL)
        try transcriptStore.save(ChatableTranscriptDocument(messages: [
            ChatableMessage(role: .user, agent: .agy, text: "salut ça va"),
            ChatableMessage(
                role: .assistant,
                agent: .agy,
                text: "Tu parles de l'affichage Markdown (`agy` et `work-sync`) dans [projet1](file:///tmp/projet1) ?\n\nDis-moi ce qui cloche."
            ),
        ]))

        let view = ChatableView(
            state: ChatableTabState(directory: tempDir.path, agent: .agy),
            connection: nil,
            transcriptStore: transcriptStore
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        // Find the assistant's KanbanMarkdownTextView and verify it is on TextKit 1 and actually draws bright glyphs.
        func findMarkdownTextViews(in root: NSView) -> [KanbanMarkdownTextView] {
            var found: [KanbanMarkdownTextView] = []
            if let tv = root as? KanbanMarkdownTextView { found.append(tv) }
            for sub in root.subviews { found.append(contentsOf: findMarkdownTextViews(in: sub)) }
            return found
        }

        let markdownTextViews = findMarkdownTextViews(in: view)
        XCTAssertEqual(markdownTextViews.count, 1)
        let tv = try XCTUnwrap(markdownTextViews.first)
        XCTAssertNil(tv.textLayoutManager, "KanbanMarkdownTextView must stay on TextKit 1 to avoid mid-draw glyph loss")
        XCTAssertNotNil(tv.layoutManager)
        XCTAssertGreaterThan(tv.bounds.width, 400)
        XCTAssertGreaterThan(tv.bounds.height, 30)

        let rep = try XCTUnwrap(tv.bitmapImageRepForCachingDisplay(in: tv.bounds))
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            tv.cacheDisplay(in: tv.bounds, to: rep)
        }
        var brightPixels = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.alphaComponent > 0.5,
                   (color.redComponent + color.greenComponent + color.blueComponent) / 3.0 > 0.55 {
                    brightPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(brightPixels, 150, "Assistant Markdown glyphs must render visibly in Dark Mode (got \(brightPixels) bright pixels)")
    }

    func testImageAttachmentsForwardToAgyClaudeAndCodexAndPersist() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // CLI argument building for all 3 agents with attached images.
        let sampleImg = tempDir.appendingPathComponent("screen.png").path
        let agyBuilt = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .agy, prompt: "Regarde", conversationID: nil, directory: tempDir.path, connection: nil, imagePaths: [sampleImg]
        ))
        XCTAssertTrue(agyBuilt.arguments.contains("--add-dir"))
        XCTAssertTrue(agyBuilt.arguments.contains(tempDir.path))
        XCTAssertTrue(agyBuilt.arguments.last?.contains(sampleImg) == true)

        let claudeBuilt = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .claude, prompt: "", conversationID: "sid-1", directory: tempDir.path, connection: nil, imagePaths: [sampleImg]
        ))
        XCTAssertTrue(claudeBuilt.arguments.contains("--add-dir"))
        XCTAssertTrue(claudeBuilt.arguments.last?.contains(sampleImg) == true)

        let codexBuilt = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .codex, prompt: "Fix UI", conversationID: "thr-1", directory: tempDir.path, connection: nil, imagePaths: [sampleImg]
        ))
        XCTAssertEqual(codexBuilt.arguments, ["exec", "resume", "thr-1", "--json", "--skip-git-repo-check", "-i", sampleImg, "-"])
        XCTAssertEqual(codexBuilt.stdinPrompt, "Fix UI")

        // Attach an NSImage in ChatableView, send image-only turn, verify state transitions & persistence.
        let storeURL = tempDir.appendingPathComponent("tab.json")
        let transcriptStore = ChatableTranscriptStore(url: storeURL)
        let view = ChatableView(
            state: ChatableTabState(directory: tempDir.path, agent: .agy),
            connection: nil,
            transcriptStore: transcriptStore
        )
        let fake = FakeChatableAgentClient()
        fake.outcomes = [.success(ChatableTurnResult(conversationID: "cid-img", responseText: "Image analysée."))]
        view.agentClient = fake

        var observedStates: [TerminalProgramStatus.State?] = []
        view.onStatusChanged = { status in observedStates.append(status?.state) }

        let img = NSImage(size: NSSize(width: 24, height: 24))
        img.lockFocus()
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: 24, height: 24).fill()
        img.unlockFocus()

        XCTAssertTrue(view.attachImage(img, filename: "capture.png"))
        XCTAssertEqual(view.pendingAttachments.count, 1)
        let savedPath = view.pendingAttachments[0].localPath
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedPath))

        let done = expectation(description: "Image turn completes")
        view.submit(prompt: "")
        XCTAssertEqual(view.agentState, .working)
        XCTAssertEqual(view.programStatus, TerminalProgramStatus(application: "antigravity", state: .working))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if !view.isRunning { done.fulfill() }
        }
        wait(for: [done], timeout: 2.0)

        XCTAssertTrue(view.pendingAttachments.isEmpty)
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(fake.requests[0].imagePaths, [savedPath])
        // Since view is not attached to a key window, completion raises `.done` (needsAttention = true).
        XCTAssertEqual(view.agentState, .done)
        XCTAssertTrue(view.needsAttention)
        XCTAssertEqual(observedStates, [.working, .done])

        view.acknowledgeStatus()
        XCTAssertEqual(view.agentState, .idle)
        XCTAssertFalse(view.needsAttention)
        XCTAssertNil(view.programStatus)

        let reloaded = transcriptStore.load()
        XCTAssertEqual(reloaded.messages.first?.attachments.count, 1)
        XCTAssertEqual(reloaded.messages.first?.attachments.first?.filename, "capture.png")
    }

    func testPasteboardImageOnlyEnablesPasteAndAttachesScreenshot() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("paste.json")
        let view = ChatableView(
            state: ChatableTabState(directory: tempDir.path, agent: .agy),
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: storeURL)
        )

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let img = NSImage(size: NSSize(width: 32, height: 20))
        img.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 32, height: 20).fill()
        img.unlockFocus()
        let png = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(img.tiffRepresentation))?.representation(using: .png, properties: [:]))

        pb.clearContents()
        pb.setData(png, forType: .png)

        XCTAssertTrue(ChatInputTextView.pasteboardContainsImage(pb))
        XCTAssertTrue(view.inputView.handleImagePaste(from: pb))
        XCTAssertEqual(view.pendingAttachments.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: view.pendingAttachments[0].localPath))
        XCTAssertTrue(view.sendButton.isEnabled)
    }

    func testConfigResolverParsesModelAndEffortAndArgumentsForwardThem() throws {
        let agyParsed = ChatableAgentConfigResolver.parseAgySettings(Data(#"{"model":"Gemini 4 Neon (High)"}"#.utf8))
        XCTAssertEqual(agyParsed.model, "Gemini 4 Neon (High)")
        XCTAssertEqual(agyParsed.effort, "high")

        let agyModels = ChatableAgentConfigResolver.parseAgyModelsOutput("""
        Fetching available models...
        gemini-4-neon-high\tGemini 4 Neon (High)
        claude-opus-5-5-high\tClaude Opus 5.5 (High)
        """)
        XCTAssertEqual(agyModels.count, 2)
        XCTAssertEqual(agyModels[0].id, "gemini-4-neon-high")

        let claudeParsed = ChatableAgentConfigResolver.parseClaudeSettings(Data(#"{"model":"opus","effortLevel":"xhigh"}"#.utf8))
        XCTAssertEqual(claudeParsed.model, "opus")
        XCTAssertEqual(claudeParsed.effort, "xhigh")

        let codexParsed = ChatableAgentConfigResolver.parseCodexConfig("""
        model = "gpt-6.3-astra"
        model_reasoning_effort = "xhigh"
        [projects."/tmp"]
        model = "ignored"
        """)
        XCTAssertEqual(codexParsed.model, "gpt-6.3-astra")
        XCTAssertEqual(codexParsed.effort, "xhigh")

        // Verify CLI argument forwarding for model & effort.
        let agyArgs = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .agy, prompt: "Hi", conversationID: nil, directory: "/tmp", connection: nil, model: "gemini-4-neon-xhigh", effort: "xhigh"
        ))
        XCTAssertEqual(agyArgs.arguments, ["--output-format", "stream-json", "--model", "gemini-4-neon-xhigh", "--effort", "xhigh", "-p", "Hi"])

        let claudeArgs = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .claude, prompt: "Hi", conversationID: nil, directory: "/tmp", connection: nil, model: "sonnet", effort: "high"
        ))
        XCTAssertTrue(claudeArgs.arguments.contains("--model"))
        XCTAssertTrue(claudeArgs.arguments.contains("sonnet"))
        XCTAssertTrue(claudeArgs.arguments.contains("--effort"))
        XCTAssertTrue(claudeArgs.arguments.contains("high"))

        let codexArgs = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .codex, prompt: "Hi", conversationID: nil, directory: "/tmp", connection: nil, model: "o3", effort: "medium"
        ))
        XCTAssertTrue(codexArgs.arguments.contains("-m"))
        XCTAssertTrue(codexArgs.arguments.contains("o3"))
        XCTAssertTrue(codexArgs.arguments.contains("model_reasoning_effort=\"medium\""))

        // Rich AGY stream events capture exact command and live tool output.
        let activeTool = Data(#"{"event":"step_update","step_update":{"conversation_id":"c1","state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"python3 main.py"}}}}"#.utf8)
        XCTAssertEqual(ChatableAgyStreamEvent.parse(line: activeTool), .toolActive(label: "Commande : python3 main.py", conversationID: "c1"))

        let doneTool = Data(#"{"event":"step_update","step_update":{"conversation_id":"c1","state":"DONE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"python3 main.py"},"output":"Command exited with code 0.\n\nResult: 42\r\n"}}}"#.utf8)
        XCTAssertEqual(
            ChatableAgyStreamEvent.parse(line: doneTool),
            .toolDone(label: "Commande : python3 main.py", output: "Command exited with code 0.\nResult: 42", conversationID: "c1")
        )
    }

    func testCompletedMessageHidesOldToolStatesAndAppliesConfigSnapshot() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ChatableTranscriptStore(url: tempDir.appendingPathComponent("clean.json"))
        try store.save(ChatableTranscriptDocument(messages: [
            ChatableMessage(role: .user, agent: .agy, text: "Crée main.py"),
            ChatableMessage(
                role: .assistant,
                agent: .agy,
                text: "Fait !",
                activities: ["Exécution d’une commande…", "Action : write_file…", "Exécution d’une commande…"]
            ),
        ]))

        let view = ChatableView(
            state: ChatableTabState(directory: tempDir.path, agent: .agy),
            connection: nil,
            transcriptStore: store
        )
        view.applyConfigSnapshot(ChatableAgentConfigSnapshot(
            agent: .agy,
            configuredModel: "Gemini 4 Neon (High)",
            configuredEffort: "high",
            availableModels: [
                ChatableModelOption(id: "gemini-4-neon-high", label: "Gemini 4 Neon (High)"),
                ChatableModelOption(id: "gemini-4-neon-xhigh", label: "Gemini 4 Neon (XHigh)"),
            ],
            availableEfforts: ["low", "medium", "high", "xhigh"]
        ))
        XCTAssertEqual(view.modelSelector.selectedItem?.title, "Gemini 4 Neon (High)")
        XCTAssertEqual(view.effortSelector.selectedItem?.title, "High")

        // Ensure no visible NSTextField in the completed transcript displays old concatenated tool states.
        func collectVisibleLabelTexts(in root: NSView) -> [String] {
            guard !root.isHidden else { return [] }
            var texts: [String] = []
            if let field = root as? NSTextField, !field.stringValue.isEmpty {
                texts.append(field.stringValue)
            }
            for sub in root.subviews { texts.append(contentsOf: collectVisibleLabelTexts(in: sub)) }
            return texts
        }
        let visibleTexts = collectVisibleLabelTexts(in: view)
        XCTAssertFalse(visibleTexts.contains { $0.contains("Action : write_file") || $0.contains("Exécution d’une commande") })
    }

    func testCmdClickOpensWebFileAndCodeBlockLinksInMarkdown() throws {
        _ = NSApplication.shared
        let markdownView = ChatMarkdownView()
        var openedURLs: [URL] = []
        markdownView.onOpenURL = { openedURLs.append($0) }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = markdownView
        markdownView.setMarkdown("""
        Voir [OpenAI](https://openai.com) et [main.py](file:///tmp/projet1/main.py#L10)

        ```
        http://localhost:3000/dashboard
        ```
        """)
        markdownView.layoutSubtreeIfNeeded()

        let tv = try XCTUnwrap(markdownView.subviews.first { $0 is KanbanMarkdownTextView } as? KanbanMarkdownTextView)
        let storage = try XCTUnwrap(tv.textStorage)
        let nsText = storage.string as NSString

        func centerPoint(of substring: String) throws -> NSPoint {
            let range = nsText.range(of: substring)
            XCTAssertNotEqual(range.location, NSNotFound, "Missing substring \(substring)")
            let lm = try XCTUnwrap(tv.layoutManager)
            let tc = try XCTUnwrap(tv.textContainer)
            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let local = NSPoint(x: rect.midX + tv.textContainerOrigin.x, y: rect.midY + tv.textContainerOrigin.y)
            return tv.convert(local, to: nil)
        }

        func sendCmdClick(on substring: String) throws {
            let pt = try centerPoint(of: substring)
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: pt,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            tv.mouseDown(with: event)
        }

        try sendCmdClick(on: "OpenAI")
        try sendCmdClick(on: "main.py")
        try sendCmdClick(on: "http://localhost:3000/dashboard")

        XCTAssertEqual(openedURLs, [
            URL(string: "https://openai.com")!,
            URL(fileURLWithPath: "/tmp/projet1/main.py"),
            URL(string: "http://localhost:3000/dashboard")!,
        ])
    }

    @MainActor
    func testControlOpenChatableCreatesSplittableTabAndSupportsRemove() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = WorkspaceStore(url: tempDir.appendingPathComponent("workspace.json"))
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.loadProjects()

        let createdSession = try await controller.performControl("mimpli_session_create", arguments: ["name": "Dev"])
        let sessionID = try XCTUnwrap(createdSession["id"] as? String)
        let paneID = try XCTUnwrap(createdSession["pane_id"] as? String)

        let opened = try await controller.performControl("mimpli_chatable_open", arguments: [
            "pane_id": paneID,
            "directory": tempDir.path,
            "agent": "claude",
            "split": true,
        ])
        let tabIDString = try XCTUnwrap(opened["tab_id"] as? String)
        let tabID = try XCTUnwrap(UUID(uuidString: tabIDString))
        XCTAssertEqual(opened["session_id"] as? String, sessionID)
        XCTAssertEqual(opened["agent"] as? String, "claude")
        XCTAssertEqual(opened["directory"] as? String, tempDir.path)

        let run = try XCTUnwrap(controller.runs[try XCTUnwrap(UUID(uuidString: sessionID))])
        XCTAssertEqual(run.record.chatableTabs?.count, 1)
        XCTAssertEqual(run.record.selectedChatableTabID, tabID)
        XCTAssertEqual(run.record.dockLayout?.root.groups.count, 2, "split: true creates a side-by-side split group")

        let state = try await controller.performControl("mimpli_state", arguments: [:])
        let loose = try XCTUnwrap(state["sessions"] as? [[String: Any]])
        let sessionSnapshot = try XCTUnwrap(loose.first { ($0["id"] as? String) == sessionID })
        let chatableTabs = try XCTUnwrap(sessionSnapshot["chatable_tabs"] as? [[String: Any]])
        XCTAssertEqual(chatableTabs.count, 1)
        XCTAssertEqual(chatableTabs[0]["id"] as? String, tabIDString)

        _ = try await controller.performControl("mimpli_remove", arguments: [
            "kind": "tab",
            "id": tabIDString,
        ])
        XCTAssertNil(run.record.chatableTabs)
        XCTAssertNil(run.record.selectedChatableTabID)

        controller.stopAll()
    }

    func testMarkdownRendersNativeTablesAndSyntaxHighlightedCodeBlocks() {
        let md = """
        | Agent | Statut | Score |
        |---|:---:|---:|
        | **AGY** | Actif | `100` |
        | Claude | Prêt | `98` |

        ```swift
        // Exemple
        func greet(name: String) -> Int {
            let msg = "Salut"
            return 42
        }
        ```
        """
        let rendered = KanbanMarkdownRenderer.render(md, style: .init(treatFirstLineAsTitle: false, allowFileLinks: true))
        let ns = rendered.string as NSString

        // Verify NSTextTableBlock is present on table cells
        let agyRange = ns.range(of: "AGY")
        XCTAssertNotEqual(agyRange.location, NSNotFound)
        let agyPara = rendered.attribute(.paragraphStyle, at: agyRange.location, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertTrue(agyPara?.textBlocks.first is NSTextTableBlock, "Markdown table should render via NSTextTableBlock")

        let scoreRange = ns.range(of: "100")
        XCTAssertNotEqual(scoreRange.location, NSNotFound)
        let scorePara = rendered.attribute(.paragraphStyle, at: scoreRange.location, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(scorePara?.alignment, .right)

        // Verify Swift syntax highlighting colors keywords, comments, strings, types, and numbers distinctly
        let funcRange = ns.range(of: "func")
        let commentRange = ns.range(of: "// Exemple")
        let stringRange = ns.range(of: "\"Salut\"")
        let typeRange = ns.range(of: "String")
        let numRange = ns.range(of: "42")
        XCTAssertNotEqual(funcRange.location, NSNotFound)
        XCTAssertNotEqual(commentRange.location, NSNotFound)
        XCTAssertNotEqual(stringRange.location, NSNotFound)
        XCTAssertNotEqual(typeRange.location, NSNotFound)
        XCTAssertNotEqual(numRange.location, NSNotFound)

        XCTAssertEqual(rendered.attribute(.foregroundColor, at: funcRange.location, effectiveRange: nil) as? NSColor, MarkdownSyntaxHighlighter.keywordColor)
        XCTAssertEqual(rendered.attribute(.foregroundColor, at: commentRange.location, effectiveRange: nil) as? NSColor, MarkdownSyntaxHighlighter.commentColor)
        XCTAssertEqual(rendered.attribute(.foregroundColor, at: stringRange.location, effectiveRange: nil) as? NSColor, MarkdownSyntaxHighlighter.stringColor)
        XCTAssertEqual(rendered.attribute(.foregroundColor, at: typeRange.location, effectiveRange: nil) as? NSColor, MarkdownSyntaxHighlighter.typeColor)
        XCTAssertEqual(rendered.attribute(.foregroundColor, at: numRange.location, effectiveRange: nil) as? NSColor, MarkdownSyntaxHighlighter.numberColor)
    }

    func testTokenUsageParsingAcrossAllAgentsAndCompactFormatting() {
        let claudeResult = Data(#"{"type":"result","is_error":false,"result":"OK","session_id":"s1","total_cost_usd":0.042,"usage":{"input_tokens":12000,"output_tokens":800,"cache_read_input_tokens":28000},"modelUsage":{"claude-sonnet-4-6":{"contextWindow":200000}}}"#.utf8)
        if case .result(_, _, _, _, let usage) = ClaudeStreamEvent.parse(line: claudeResult) {
            XCTAssertEqual(usage?.inputTokens, 12000)
            XCTAssertEqual(usage?.outputTokens, 800)
            XCTAssertEqual(usage?.cachedInputTokens, 28000)
            XCTAssertEqual(usage?.contextWindow, 200000)
            XCTAssertEqual(usage?.compactDisplay(agent: .claude, modelHint: nil), "20% ctx · 40.8k tok · $0.04")
        } else {
            XCTFail("Expected Claude result with usage")
        }

        let codexDone = Data(#"{"type":"turn.completed","usage":{"input_tokens":10000,"cached_input_tokens":4000,"output_tokens":600}}"#.utf8)
        if case .turnCompleted(let usage) = CodexStreamEvent.parse(line: codexDone) {
            XCTAssertEqual(usage?.inputTokens, 10000)
            XCTAssertEqual(usage?.cachedInputTokens, 4000)
            XCTAssertEqual(usage?.outputTokens, 600)
        } else {
            XCTFail("Expected Codex turnCompleted with usage")
        }

        let agyUsage = Data(#"{"event":"step_update","step_update":{"conversation_id":"c1","step_type":"agent_response","state":"DONE","usage":{"input_tokens":50000,"output_tokens":1200}}}"#.utf8)
        if case .usage(let usage, let cid) = ChatableAgyStreamEvent.parse(line: agyUsage) {
            XCTAssertEqual(cid, "c1")
            XCTAssertEqual(usage.inputTokens, 50000)
            XCTAssertEqual(usage.outputTokens, 1200)
        } else {
            XCTFail("Expected AGY step_update usage")
        }
    }

    func testInteractiveQuestionDetectionStructuredAndFallback() {
        // 1. Structured ask_question tool from AGY
        let askLine = Data(#"{"event":"step_update","step_update":{"conversation_id":"c2","step_type":"tool","state":"ACTIVE","tool_name":"ask_question","tool_info":{"name":"ask_question","parameters":{"questions":[{"question":"Quelle cible ?","options":["(Recommended) Prod","Staging"]}]}}}}"#.utf8)
        if case .questionPrompts(let prompts, _) = ChatableAgyStreamEvent.parse(line: askLine) {
            XCTAssertEqual(prompts.count, 1)
            XCTAssertEqual(prompts[0].question, "Quelle cible ?")
            XCTAssertEqual(prompts[0].options.count, 2)
            XCTAssertEqual(prompts[0].options[0].label, "Prod")
            XCTAssertTrue(prompts[0].options[0].isRecommended)
        } else {
            XCTFail("Expected ask_question prompts")
        }

        // 2. Fallback numbered choices in finished Markdown
        let numbered = """
        Quelle approche préfères-tu ?
        1. Migration rapide (recommandé)
        2. Refonte complète
        """
        let detectedChoices = ChatableQuestionDetector.detectFallbackChoices(in: numbered)
        XCTAssertEqual(detectedChoices.first?.options.count, 2)
        XCTAssertTrue(detectedChoices.first?.options[0].isRecommended == true)

        // 3. Fallback approval prompt
        let approval = "Tout est prêt sur dev. Tu veux que je passe en prod ?"
        let approvalChoices = ChatableQuestionDetector.detectFallbackChoices(in: approval)
        XCTAssertEqual(approvalChoices.first?.options.map(\.label), ["Oui, vas-y", "Non"])
    }

    func testAutocompleteParserFileIndexAndSlashCatalog() throws {
        // Trigger detection
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "/comp", caretLocation: 5),
            .slash(query: "comp", range: NSRange(location: 0, length: 5))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "Regarde @Sources/Chat", caretLocation: 21),
            .file(query: "Sources/Chat", range: NSRange(location: 8, length: 13))
        )
        XCTAssertNil(ChatableAutocompleteParser.activeTrigger(in: "email test@example.com", caretLocation: 22))

        // Local file scan & ranking
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let srcDir = tempDir.appendingPathComponent("Sources", isDirectory: true)
        let gitDir = tempDir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try Data("a".utf8).write(to: srcDir.appendingPathComponent("ChatableView.swift"))
        try Data("b".utf8).write(to: tempDir.appendingPathComponent("README.md"))
        try Data("ignored".utf8).write(to: gitDir.appendingPathComponent("HEAD"))

        let scanned = ChatableFileIndex.scanLocal(directory: tempDir.path)
        XCTAssertEqual(scanned, ["README.md", "Sources/ChatableView.swift"])
        XCTAssertEqual(ChatableFileIndex.filter(scanned, query: "Chatable"), ["Sources/ChatableView.swift"])

        let mention = ChatableAutocompleteParser.mentionToken(
            for: srcDir.appendingPathComponent("ChatableView.swift"),
            relativeTo: tempDir.path
        )
        XCTAssertEqual(mention, "@Sources/ChatableView.swift")

        let filteredSlash = ChatableSlashCatalog.filter(ChatableSlashCatalog.builtInCommands, query: "comp")
        XCTAssertEqual(filteredSlash.first?.command, "/compact")
    }

    @MainActor
    func testQueuePromptAutoDequeuesPromptRecallHistoryArchiveAndAutocompleteInView() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ChatableTranscriptStore(url: tempDir.appendingPathComponent("tab.json"))
        let view = ChatableView(
            state: ChatableTabState(directory: tempDir.path, agent: .claude),
            connection: nil,
            transcriptStore: store
        )

        final class ControlledRunner: ChatableAgentRunning {
            var prompts: [String] = []
            var completions: [@Sendable (ChatableTurnOutcome) -> Void] = []
            var updates: [@Sendable (ChatableStreamUpdate) -> Void] = []

            final class Handle: ChatableTurnHandle { func cancel() {} }

            func runTurn(
                _ request: ChatableTurnRequest,
                onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
                onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
            ) -> ChatableTurnHandle {
                prompts.append(request.prompt)
                updates.append(onUpdate)
                completions.append(onComplete)
                return Handle()
            }
        }

        let runner = ControlledRunner()
        view.agentClient = runner

        // 1. Submit first prompt, then enqueue second prompt while first is still running
        view.submit(prompt: "Premier prompt")
        XCTAssertTrue(view.isRunning)
        view.submit(prompt: "Deuxième en file")
        XCTAssertEqual(view.queuedPrompts.count, 1)
        XCTAssertEqual(view.queuedPrompts[0].text, "Deuxième en file")

        // Complete first turn with usage -> second prompt should auto-dequeue and start!
        runner.completions[0](.success(ChatableTurnResult(
            conversationID: "sid-q1",
            responseText: "Réponse 1",
            usage: ChatableUsageSummary(inputTokens: 1000, outputTokens: 200)
        )))
        let exp1 = expectation(description: "Dequeue second prompt")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { exp1.fulfill() }
        wait(for: [exp1], timeout: 2.0)

        XCTAssertEqual(runner.prompts, ["Premier prompt", "Deuxième en file"])
        XCTAssertEqual(view.queuedPrompts.count, 0)
        XCTAssertFalse(view.usageLabel.isHidden)

        // Complete second turn
        runner.completions[1](.success(ChatableTurnResult(conversationID: "sid-q1", responseText: "Réponse 2")))
        let exp2 = expectation(description: "Second turn done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { exp2.fulfill() }
        wait(for: [exp2], timeout: 2.0)
        XCTAssertFalse(view.isRunning)

        // 2. Up arrow in empty input recalls previous user prompts
        let upEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 126
        ))
        XCTAssertTrue(view.handleInputSpecialKey(upEvent))
        XCTAssertEqual(view.inputView.string, "Deuxième en file")
        XCTAssertTrue(view.handleInputSpecialKey(upEvent))
        XCTAssertEqual(view.inputView.string, "Premier prompt")

        // 3. @ file autocomplete
        view.setIndexedFilesForTesting(["Sources/App.swift", "README.md"])
        view.inputView.string = "Check @App"
        view.inputView.setSelectedRange(NSRange(location: 10, length: 0))
        view.refreshAutocomplete()
        XCTAssertFalse(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inlineMenu.items, [.file(relativePath: "Sources/App.swift")])
        view.applyAutocompleteItem(.file(relativePath: "Sources/App.swift"))
        XCTAssertEqual(view.inputView.string, "Check @Sources/App.swift ")

        // 4. Conversation archive & restore per folder
        let archived = view.archivedConversations()
        XCTAssertEqual(archived.count, 1)
        XCTAssertEqual(archived[0].messages.count, 4)

        // Reset via /new then restore previous conversation
        view.submit(prompt: "/new")
        XCTAssertEqual(view.transcript.messages.count, 0)
        XCTAssertEqual(view.archivedConversations().count, 1)

        view.restoreConversation(archived[0])
        XCTAssertEqual(view.transcript.messages.count, 4)
        XCTAssertEqual(view.state.conversationID(for: .claude), "sid-q1")
    }

    func testBatch2RegressionsArrowsUsageMarkdownSyntaxAndSymlinks() throws {
        _ = NSApplication.shared

        // 1. Hardware macOS arrow keys include .numericPad and .function flags; prompt history recall must work.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("chatable-b2-\(UUID())")
        let targetDir = tempDir.appendingPathComponent("real-project")
        let symlinkDir = tempDir.appendingPathComponent("link-project")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try "hello".write(to: targetDir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: targetDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Symlinked folder scan must return files instead of [].
        XCTAssertEqual(ChatableFileIndex.scanLocal(directory: symlinkDir.path), ["App.swift"])

        // Archive keys must separate local and SSH connections for the same directory string.
        let localArchive = ChatableConversationArchive(directory: "/tmp/proj", connectionID: nil, rootDirectory: tempDir)
        let remoteArchive = ChatableConversationArchive(directory: "/tmp/proj", connectionID: UUID(), rootDirectory: tempDir)
        XCTAssertNotEqual(localArchive.url, remoteArchive.url)

        // Codex usage must not double-count cached_input_tokens, and merged() clears stale cache on cache miss.
        let codexLine = Data(#"{"type":"turn.completed","usage":{"input_tokens":50000,"cached_input_tokens":45000,"output_tokens":1000}}"#.utf8)
        if case .turnCompleted(let usage) = CodexStreamEvent.parse(line: codexLine) {
            XCTAssertEqual(usage?.totalContextTokens, 50_000)
            let miss = ChatableUsageSummary(inputTokens: 12_000, outputTokens: 500, cachedInputTokens: 0)
            let merged = usage?.merged(with: miss)
            XCTAssertEqual(merged?.cachedInputTokens, 0)
            XCTAssertEqual(merged?.totalContextTokens, 12_000)
        } else {
            XCTFail("Expected turnCompleted event")
        }

        // Claude assistant message with both tool_use and text/usage emits all events.
        let claudeAssistant = Data(#"{"type":"assistant","session_id":"s1","message":{"usage":{"input_tokens":100,"output_tokens":20},"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/tmp/a.swift"}},{"type":"text","text":"Fait."}]}}"#.utf8)
        let parsedEvents = ClaudeStreamEvent.parseAll(line: claudeAssistant)
        XCTAssertEqual(parsedEvents.count, 2)

        // Real hardware arrow key event with .numericPad + .function recalls history in ChatableView.
        let store = ChatableTranscriptStore(url: tempDir.appendingPathComponent("tab.json"))
        let view = ChatableView(state: ChatableTabState(directory: targetDir.path, agent: .claude), connection: nil, transcriptStore: store)
        let fake = FakeChatableAgentClient()
        fake.outcomes = [.success(ChatableTurnResult(conversationID: "c1", responseText: "OK"))]
        view.agentClient = fake
        view.submit(prompt: "Premier")
        let done = expectation(description: "turn done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { done.fulfill() }
        wait(for: [done], timeout: 2)
        let hwUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 126
        ))
        XCTAssertTrue(view.handleInputSpecialKey(hwUp))
        XCTAssertEqual(view.inputView.string, "Premier")

        // 4-backtick code fence containing nested 3-backtick fence stays intact, and table preserves inline-code pipes & backslashes.
        let md = """
        ````markdown
        ```swift
        let x = 1
        ```
        ````

        | Type | Exemple |
        | --- | --- |
        | Union | `a | b` |
        | Esc | `\\n` |
        """
        let rendered = KanbanMarkdownRenderer.render(md).string
        XCTAssertTrue(rendered.contains("let x = 1"))
        XCTAssertTrue(rendered.contains("a | b"))
        XCTAssertTrue(rendered.contains("\\n"))

        // Rust lifetimes must not turn the rest of the line into a string literal.
        let codeFont = WorkspaceTheme.mono(12)
        let para = NSParagraphStyle.default
        let rust = MarkdownSyntaxHighlighter.highlight(
            "fn foo<'a>(s: &'a str) -> &'a str",
            language: "rust",
            font: codeFont,
            baseColor: WorkspaceTheme.text,
            paragraphStyle: para
        )
        XCTAssertEqual(rust.string, "fn foo<'a>(s: &'a str) -> &'a str")
        let fnRange = (rust.string as NSString).range(of: "str")
        let fnColor = rust.attribute(.foregroundColor, at: fnRange.location, effectiveRange: nil) as? NSColor
        let stringSample = MarkdownSyntaxHighlighter.highlight(
            "\"hello\"",
            language: "rust",
            font: codeFont,
            baseColor: WorkspaceTheme.text,
            paragraphStyle: para
        )
        let strColor = stringSample.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor
        XCTAssertNotEqual(fnColor, strColor, "Rust lifetime 'a must not swallow following tokens into a string")
    }

    func testDetachedRemoteChatableRunnerSurvivesDisconnectAndResumesWithoutLoss() throws {
        // 1. Sentinel parsing
        let sentinelLine = Data(#"{"__termia_remote_run_done__":true,"exit_code":0,"stderr":"","missing":false}"#.utf8)
        let parsed = try XCTUnwrap(ChatableCLIClient.parseRemoteRunDoneSentinel(sentinelLine))
        XCTAssertEqual(parsed, .init(exitCode: 0, stderr: "", missing: false))
        XCTAssertNil(ChatableCLIClient.parseRemoteRunDoneSentinel(Data(#"{"event":"init"}"#.utf8)))

        // 2. Real end-to-end detached worker execution + simulated SSH drop mid-stream + seamless byte-offset resume
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatable-detached-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let fakeBin = fakeHome.appendingPathComponent(".local/bin", isDirectory: true)
        let workDir = tempRoot.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fakeAgy = fakeBin.appendingPathComponent("agy")
        let agyScript = """
        #!/usr/bin/env python3
        import json, sys, time
        print(json.dumps({"event": "init", "conversation_id": "cid-detached"}), flush=True)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "cid-detached", "step_type": "agent_response", "text_delta": "Premiere partie. "}}), flush=True)
        time.sleep(0.6)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "cid-detached", "step_type": "agent_response", "text_delta": "Seconde partie."}}), flush=True)
        print(json.dumps({"event": "result", "result": {"conversation_id": "cid-detached", "status": "SUCCESS", "response": "Premiere partie. Seconde partie."}}), flush=True)
        """
        try agyScript.write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var sshInvocations = 0
            var didDropFirstConnection = false
            var streamedText = ""
            var sawReconnectActivity = false
            var completedOutcome: ChatableTurnOutcome?

            func nextInvocation() -> Int {
                lock.lock()
                defer { lock.unlock() }
                sshInvocations += 1
                return sshInvocations
            }

            func recordDelta(_ delta: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                streamedText.append(delta)
                if !didDropFirstConnection && streamedText.contains("Premiere partie.") {
                    didDropFirstConnection = true
                    return true
                }
                return false
            }

            func markReconnectActivity() {
                lock.lock()
                defer { lock.unlock() }
                sawReconnectActivity = true
            }

            func setOutcome(_ outcome: ChatableTurnOutcome) {
                lock.lock()
                defer { lock.unlock() }
                completedOutcome = outcome
            }

            func snapshot() -> (invocations: Int, text: String, sawReconnect: Bool, outcome: ChatableTurnOutcome?) {
                lock.lock()
                defer { lock.unlock() }
                return (sshInvocations, streamedText, sawReconnectActivity, completedOutcome)
            }
        }

        let box = CaptureBox()
        let firstChunkArrived = expectation(description: "first delta arrived before simulated SSH drop")
        let fakeHomePath = fakeHome.path

        // First invocation simulates an abrupt SSH drop (exit 255) right after flushing the first 2 NDJSON lines,
        // while the detached setsid worker keeps running in the background and finishes writing to stdout.jsonl.
        let client = ChatableCLIClient(
            sshProcessFactory: { _, remoteCmd in
                let attempt = box.nextInvocation()
                let envWrapped = "export HOME=\(ShellQuote.quote(fakeHomePath)); \(remoteCmd)"
                if attempt == 1 {
                    let dropWrapper = """
                    import subprocess, sys
                    p = subprocess.Popen(["/bin/sh", "-c", sys.argv[1]], stdin=sys.stdin, stdout=subprocess.PIPE, stderr=sys.stderr)
                    lines = 0
                    while True:
                        line = p.stdout.readline()
                        if not line:
                            break
                        sys.stdout.buffer.write(line)
                        sys.stdout.buffer.flush()
                        lines += 1
                        if lines >= 2:
                            p.terminate()
                            p.wait()
                            sys.stderr.write("client_loop: send disconnect: Broken pipe\\n")
                            sys.exit(255)
                    sys.exit(p.wait())
                    """
                    return (URL(fileURLWithPath: "/usr/bin/python3"), ["-c", dropWrapper, envWrapped])
                }
                return (URL(fileURLWithPath: "/bin/sh"), ["-c", envWrapped])
            },
            remoteCancelExecutor: { _, _ in },
            reconnectDelays: [0.05, 0.05]
        )

        let connection = SSHConnection(name: "agentia", host: "agentia.invalid")
        let request = ChatableTurnRequest(
            agent: .agy,
            prompt: "Continue apres veille",
            conversationID: nil,
            directory: workDir.path,
            connection: connection
        )

        let done = expectation(description: "detached remote turn completed after reconnect")

        let handle = client.runTurn(
            request,
            onUpdate: { update in
                switch update {
                case .textDelta(let delta):
                    if box.recordDelta(delta) {
                        firstChunkArrived.fulfill()
                    }
                case .activity(let label):
                    if label?.contains("reconnexion") == true {
                        box.markReconnectActivity()
                    }
                default:
                    break
                }
            },
            onComplete: { outcome in
                box.setOutcome(outcome)
                done.fulfill()
            }
        )
        _ = handle

        wait(for: [firstChunkArrived, done], timeout: 15)

        let snap = box.snapshot()
        XCTAssertGreaterThanOrEqual(snap.invocations, 2, "Client must reconnect after mid-turn SSH drop")
        XCTAssertTrue(snap.sawReconnect, "User should see reconnect status while remote worker continues")
        XCTAssertEqual(snap.text, "Premiere partie. Seconde partie.", "Resume must not duplicate or lose streamed deltas")
        guard case .success(let result) = snap.outcome else {
            return XCTFail("Expected success outcome, got \(String(describing: snap.outcome))")
        }
        XCTAssertEqual(result.conversationID, "cid-detached")
        XCTAssertEqual(result.responseText, "Premiere partie. Seconde partie.")
    }

    func testChatableViewDetachesRemoteRunOnQuitAndResumesOnReload() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatable-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class DetachableHandle: ChatableTurnHandle {
            var cancelCount = 0
            var detachCount = 0
            func cancel() { cancelCount += 1 }
            func detach() { detachCount += 1 }
        }

        final class ResumableRunner: ChatableAgentRunning {
            var requests: [ChatableTurnRequest] = []
            var handles: [DetachableHandle] = []
            var updateCallbacks: [@Sendable (ChatableStreamUpdate) -> Void] = []
            var completeCallbacks: [@Sendable (ChatableTurnOutcome) -> Void] = []

            func runTurn(
                _ request: ChatableTurnRequest,
                onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
                onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
            ) -> ChatableTurnHandle {
                requests.append(request)
                let handle = DetachableHandle()
                handles.append(handle)
                updateCallbacks.append(onUpdate)
                completeCallbacks.append(onComplete)
                return handle
            }
        }

        let store = ChatableTranscriptStore(url: tempDir.appendingPathComponent("remote-tab.json"))
        let connection = SSHConnection(name: "agentia", host: "agentia.invalid")
        let initialState = ChatableTabState(directory: "/home/agentia/Projects", agent: .agy)
        let firstRunner = ResumableRunner()
        let firstView = ChatableView(
            state: initialState,
            connection: connection,
            transcriptStore: store,
            agentClient: firstRunner
        )

        firstView.submit(prompt: "Travaille en arriere-plan")
        XCTAssertEqual(firstRunner.requests.count, 1)
        firstRunner.updateCallbacks[0](.remoteRunStarted(runID: "run-abc-123"))
        firstRunner.updateCallbacks[0](.conversationID("conv-remote-1"))
        firstRunner.updateCallbacks[0](.textDelta("Debut "))
        firstRunner.updateCallbacks[0](.remoteRunProgress(runID: "run-abc-123", stdoutOffset: 128))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Simulate app quit -> detach ONLY, never cancel remote agent.
        firstView.detachCurrentTurn()
        XCTAssertEqual(firstRunner.handles[0].detachCount, 1)
        XCTAssertEqual(firstRunner.handles[0].cancelCount, 0)

        let saved = store.load()
        XCTAssertEqual(saved.activeRemoteRun?.runID, "run-abc-123")
        XCTAssertEqual(saved.activeRemoteRun?.stdoutOffset, 128)
        XCTAssertEqual(saved.messages.last?.text, "Debut ")

        // Simulate relaunch -> ChatableView automatically re-attaches from saved byte offset.
        let resumedRunner = ResumableRunner()
        let reloadedView = ChatableView(
            state: firstView.state,
            connection: connection,
            transcriptStore: store,
            agentClient: resumedRunner
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(resumedRunner.requests.count, 1)
        XCTAssertEqual(resumedRunner.requests[0].runID, "run-abc-123")
        XCTAssertEqual(resumedRunner.requests[0].resumeOffset, 128)
        XCTAssertEqual(resumedRunner.requests[0].initialResponseText, "Debut ")
        XCTAssertTrue(reloadedView.isRunning)

        resumedRunner.updateCallbacks[0](.textDelta("et fin."))
        resumedRunner.completeCallbacks[0](.success(ChatableTurnResult(
            conversationID: "conv-remote-1",
            responseText: "Debut et fin."
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(reloadedView.isRunning)
        XCTAssertEqual(reloadedView.transcript.messages.last?.text, "Debut et fin.")
        XCTAssertNil(store.load().activeRemoteRun)

        // Explicit Stop MUST call cancel() (not detach()) and clear activeRemoteRun.
        reloadedView.submit(prompt: "Autre tour")
        resumedRunner.updateCallbacks[1](.remoteRunStarted(runID: "run-stop-456"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        reloadedView.stopCurrentTurn()
        XCTAssertEqual(resumedRunner.handles[1].cancelCount, 1)
        XCTAssertEqual(resumedRunner.handles[1].detachCount, 0)
        XCTAssertNil(store.load().activeRemoteRun)
    }

    @MainActor
    func testQueuedPromptPreviewAndRowAvoidGenericFileLabels() throws {
        _ = NSApplication.shared

        let multiline = ChatableQueuedPrompt(text: "  Vérifie le déploiement\n\t et les logs   prod ")
        XCTAssertEqual(multiline.previewText, "Vérifie le déploiement et les logs prod")

        let singleImage = ChatableQueuedPrompt(
            text: "",
            attachments: [ChatableImageAttachment(filename: "maquette-composer.png", localPath: "/tmp/maquette.png")]
        )
        XCTAssertEqual(singleImage.previewText, "maquette-composer.png")

        let anonymousImage = ChatableQueuedPrompt(
            text: "   ",
            attachments: [ChatableImageAttachment(filename: " ", localPath: "/tmp/a.png")]
        )
        XCTAssertEqual(anonymousImage.previewText, "Image jointe")

        let multipleImages = ChatableQueuedPrompt(
            text: "",
            attachments: [
                ChatableImageAttachment(filename: "a.png", localPath: "/tmp/a.png"),
                ChatableImageAttachment(filename: "b.png", localPath: "/tmp/b.png"),
            ]
        )
        XCTAssertEqual(multipleImages.previewText, "2 images jointes")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class IdleRunner: ChatableAgentRunning {
            final class Handle: ChatableTurnHandle { func cancel() {} }
            func runTurn(
                _ request: ChatableTurnRequest,
                onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
                onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
            ) -> ChatableTurnHandle { Handle() }
        }

        let store = ChatableTranscriptStore(url: tempDir.appendingPathComponent("tab.json"))
        let view = ChatableView(
            state: ChatableTabState(directory: tempDir.path, agent: .claude, mode: .cto),
            connection: nil,
            transcriptStore: store,
            agentClient: IdleRunner()
        )
        view.submit(prompt: "Tour en cours")
        view.enqueuePrompt(text: "Vérifie aussi\nles migrations SQL")
        view.enqueuePrompt(
            text: "",
            attachments: [ChatableImageAttachment(filename: "capture-header.png", localPath: "/tmp/capture-header.png")]
        )

        func collectAllLabels(in root: NSView) -> [NSTextField] {
            var result: [NSTextField] = []
            for child in root.subviews {
                if let label = child as? NSTextField { result.append(label) }
                result.append(contentsOf: collectAllLabels(in: child))
            }
            return result
        }

        let previewLabels = collectAllLabels(in: view)
            .filter { $0.accessibilityIdentifier() == "chatable.queuedPrompt.preview" }
            .map(\.stringValue)
        XCTAssertEqual(previewLabels, ["Vérifie aussi les migrations SQL", "capture-header.png"])

        let allTexts = collectAllLabels(in: view).map(\.stringValue)
        XCTAssertFalse(allTexts.contains(where: { $0.hasPrefix("Fichier ") || $0.hasPrefix("File ") || $0.hasPrefix("Fil ") }))
    }
}

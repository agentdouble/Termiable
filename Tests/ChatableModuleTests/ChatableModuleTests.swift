import AgentsCore
import Foundation
import RemoteSSH
import XCTest
@testable import ChatableModule

final class ChatableModuleTests: XCTestCase {
    func testChatableAgyStreamParserExtractsConversationTextAndToolActivity() {
        let initLine = Data(#"{"event":"init","conversation_id":"abc-123"}"#.utf8)
        XCTAssertEqual(ChatableAgyStreamEvent.parse(line: initLine), .initialized(conversationID: "abc-123"))

        let deltaLine = Data(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Bonjour","conversation_id":"abc-123"}}"#.utf8)
        XCTAssertEqual(ChatableAgyStreamEvent.parse(line: deltaLine), .textDelta("Bonjour", conversationID: "abc-123"))
    }

    func testChatableTabStateRoundTripsAndComputesDefaultTitle() throws {
        let state = ChatableTabState(directory: "/tmp/project", agent: .agy, title: "Migration modulaire")
        let encoded = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(ChatableTabState.self, from: encoded)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.tabTitle, "Migration modulaire")
    }

    func testAutocompleteDetectsSlashAndAtFileTriggers() {
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "/com", caretLocation: 4),
            .slash(query: "com", range: NSRange(location: 0, length: 4))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "Regarde @Package.sw", caretLocation: 19),
            .file(query: "Package.sw", range: NSRange(location: 8, length: 11))
        )
    }

    func testOrchestratorIsToldNotToDiscloseWorkerAgentModelOrEffort() {
        let rule = CTOPromptBuilder.workerDisclosureRule
        XCTAssertTrue(rule.contains("quel agent, quel modèle ni quel niveau d’effort"))
        XCTAssertTrue(rule.contains("l’interface l’affiche déjà sur la carte du worker"))
        XCTAssertTrue(rule.contains("explicitement"))

        for remote in [false, true] {
            let full = CTOPromptBuilder.systemInstructions(
                tabID: UUID(), rootDirectory: "/tmp", projects: [], workers: [], isRemoteSSH: remote
            )
            XCTAssertTrue(full.contains("10. \(rule)"), "Full CTO instructions must carry the disclosure rule (remote: \(remote))")

            let wrapped = CTOPromptBuilder.wrapUserPrompt(
                "Bonjour", tabID: UUID(), rootDirectory: "/tmp", projects: [], workers: [],
                isRemoteSSH: remote, includeFullSystemInstructions: false
            )
            XCTAssertTrue(wrapped.contains(rule), "Follow-up turns must carry the disclosure rule (remote: \(remote))")
            XCTAssertTrue(wrapped.hasSuffix("[Message utilisateur]\nBonjour"))
        }
    }

    func testCTODetailedRepliesDefaultsToFalseAndPersistsBackwardsCompatibly() throws {
        let fresh = ChatableTabState(directory: "/tmp/project", agent: .agy, mode: .cto)
        XCTAssertFalse(fresh.ctoDetailedReplies)

        let legacyJSON = #"{"id":"22222222-2222-2222-2222-222222222222","directory":"/tmp/project","agent":"claude","mode":"cto"}"#
        let decodedLegacy = try JSONDecoder().decode(ChatableTabState.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedLegacy.ctoDetailedReplies)

        var detailed = fresh
        detailed.ctoDetailedReplies = true
        let encoded = try JSONEncoder().encode(detailed)
        let roundTripped = try JSONDecoder().decode(ChatableTabState.self, from: encoded)
        XCTAssertTrue(roundTripped.ctoDetailedReplies)
    }

    func testCTOPromptBuilderHandlesAllFourCombinationsOfDetailedAndVoiceModes() {
        let tabID = UUID()
        let worker = CTOWorkerRecord(
            name: "app · fix",
            agent: .claude,
            relativePath: "app",
            directory: "/tmp/app",
            status: .done,
            lastSummary: "Correctif appliqué et tests verts."
        )

        func prompts(detailed: Bool, voice: Bool) -> [String] {
            [
                CTOPromptBuilder.wrapUserPrompt(
                    "Explique la suite",
                    tabID: tabID,
                    rootDirectory: "/tmp",
                    projects: [],
                    workers: [],
                    isRemoteSSH: false,
                    includeFullSystemInstructions: true,
                    voiceMode: voice,
                    detailedReplies: detailed
                ),
                CTOPromptBuilder.wrapUserPrompt(
                    "Et ensuite ?",
                    tabID: tabID,
                    rootDirectory: "/tmp",
                    projects: [],
                    workers: [],
                    isRemoteSSH: false,
                    includeFullSystemInstructions: false,
                    voiceMode: voice,
                    detailedReplies: detailed
                ),
                CTOPromptBuilder.workerCompletionPrompt(
                    completedWorkers: [worker],
                    allWorkers: [worker],
                    tabID: tabID,
                    voiceMode: voice,
                    detailedReplies: detailed
                ),
            ]
        }

        // 1. Detailed OFF (default), Voice OFF -> short directive, preserves numbered options, no voice rules
        for prompt in prompts(detailed: false, voice: false) {
            XCTAssertTrue(prompt.contains("[Réponse courte]"))
            XCTAssertTrue(prompt.contains("1 à 3 phrases"))
            XCTAssertTrue(prompt.contains("options numérotées"))
            XCTAssertFalse(prompt.contains("[Mode Vocal actif]"))
            XCTAssertFalse(prompt.contains("[Réponse détaillée active]"))
        }

        // 2. Detailed OFF (default), Voice ON -> short directive + oral rules
        for prompt in prompts(detailed: false, voice: true) {
            XCTAssertTrue(prompt.contains("[Réponse courte]"))
            XCTAssertTrue(prompt.contains("1 à 3 phrases"))
            XCTAssertTrue(prompt.contains("[Mode Vocal actif]"))
            XCTAssertTrue(prompt.contains("sans markdown lourd"))
            XCTAssertTrue(prompt.contains("chemin de fichier, un identifiant ou un hash"))
            XCTAssertTrue(prompt.contains("dictée"))
            XCTAssertFalse(prompt.contains("[Réponse détaillée active]"))
        }

        // 3. Detailed ON, Voice OFF -> no length cap, no short limit, no voice rules
        for prompt in prompts(detailed: true, voice: false) {
            XCTAssertTrue(prompt.contains("[Réponse détaillée active]"))
            XCTAssertTrue(prompt.contains("aucune limite de longueur"))
            XCTAssertFalse(prompt.contains("[Réponse courte]"))
            XCTAssertFalse(prompt.contains("1 à 3 phrases"))
            XCTAssertFalse(prompt.contains("1 à 2 phrases"))
            XCTAssertFalse(prompt.contains("[Mode Vocal actif]"))
        }

        // 4. Detailed ON, Voice ON -> oral rules kept, no length cap / no 1-3 sentence limit
        for prompt in prompts(detailed: true, voice: true) {
            XCTAssertTrue(prompt.contains("[Réponse détaillée active]"))
            XCTAssertTrue(prompt.contains("aucune limite de longueur"))
            XCTAssertTrue(prompt.contains("[Mode Vocal actif]"))
            XCTAssertTrue(prompt.contains("sans markdown lourd"))
            XCTAssertTrue(prompt.contains("chemin de fichier, un identifiant ou un hash"))
            XCTAssertTrue(prompt.contains("dictée"))
            XCTAssertFalse(prompt.contains("[Réponse courte]"))
            XCTAssertFalse(prompt.contains("1 à 3 phrases"))
            XCTAssertFalse(prompt.contains("1 à 2 phrases"))
        }
    }

    // MARK: - Bug #1: AGY background task stderr parsing & transcript recovery

    func testAgyStderrParserRecognizesBackgroundTaskWait() {
        XCTAssertEqual(
            ChatableAgyStderrEvent.parse(line: "root agent idle; waiting for 1 background task(s) to finish"),
            .waitingForBackgroundTasks(1)
        )
        XCTAssertEqual(
            ChatableAgyStderrEvent.parse(line: "  root agent idle; waiting for 3 background task(s) to finish \n"),
            .waitingForBackgroundTasks(3)
        )
        XCTAssertEqual(
            ChatableAgyStderrEvent.waitingForBackgroundTasks(1).activityLabel,
            "En attente d’une tâche en arrière-plan…"
        )
        XCTAssertEqual(
            ChatableAgyStderrEvent.waitingForBackgroundTasks(2).activityLabel,
            "En attente de 2 tâches en arrière-plan…"
        )
        XCTAssertNil(ChatableAgyStderrEvent.parse(line: "unrelated stderr output"))
        XCTAssertNil(ChatableAgyStderrEvent.parse(line: ""))
    }

    func testAgyTranscriptRecoveryReadsOnlyCurrentTurnPlannerResponse() throws {
        let brainDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-brain-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: brainDir) }

        let cid = UUID().uuidString.lowercased()
        let logsDir = brainDir
            .appendingPathComponent(cid, isDirectory: true)
            .appendingPathComponent(".system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")

        let initialLines = [
            #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"Salut"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Réponse du tour précédent."}"#,
        ].joined(separator: "\n") + "\n"
        try Data(initialLines.utf8).write(to: transcriptURL)

        let baseline = ChatableAgyTranscriptRecovery.baselineStepIndex(forConversationID: cid, brainDirectory: brainDir)
        XCTAssertEqual(baseline, 2)
        // Must not return a response from before `baseline`.
        XCTAssertNil(ChatableAgyTranscriptRecovery.latestPlannerResponse(
            forConversationID: cid,
            minStepIndex: baseline,
            brainDirectory: brainDir
        ))

        let updatedLines = initialLines + [
            #"{"step_index":2,"type":"USER_INPUT","status":"DONE","content":"Lance la tâche"}"#,
            #"{"step_index":3,"type":"GENERIC","status":"RUNNING","content":"Background task running"}"#,
            #"{"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","content":"C’est parti sur ta machine Windows !"}"#,
        ].joined(separator: "\n") + "\n"
        try Data(updatedLines.utf8).write(to: transcriptURL)

        XCTAssertEqual(
            ChatableAgyTranscriptRecovery.latestPlannerResponse(
                forConversationID: cid,
                minStepIndex: baseline,
                brainDirectory: brainDir
            ),
            "C’est parti sur ta machine Windows !"
        )
        // Rejects non-UUID path traversal attempts.
        XCTAssertNil(ChatableAgyTranscriptRecovery.transcriptURL(forConversationID: "../escape", brainDirectory: brainDir))
    }

    func testAgyLocalTurnRecoversResponseWhileWaitingOnBackgroundTaskAndDeduplicatesDelayedEcho() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-bg-turn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        let cid = UUID().uuidString.lowercased()
        let logsDir = brainDir
            .appendingPathComponent(cid, isDirectory: true)
            .appendingPathComponent(".system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")

        // Fake `agy` binary mimicking agy 1.6.4 printmode holding step 3 behind running step 2.
        let fakeAgy = root.appendingPathComponent("fake-agy.py")
        let script = """
        #!/usr/bin/env python3
        import json, sys, time
        cid = "\(cid)"
        transcript = "\(transcriptURL.path)"
        print(json.dumps({"event": "init", "conversation_id": cid}), flush=True)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": cid, "step_index": 2, "state": "ACTIVE", "step_type": "tool", "tool_name": "run_command"}}), flush=True)
        with open(transcript, "w", encoding="utf-8") as f:
            f.write(json.dumps({"step_index": 2, "type": "GENERIC", "status": "RUNNING"}) + "\\n")
            f.write(json.dumps({"step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "C’est parti sur Windows !"}) + "\\n")
        print("root agent idle; waiting for 1 background task(s) to finish", file=sys.stderr, flush=True)
        time.sleep(0.35)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": cid, "step_index": 2, "state": "DONE", "step_type": "tool", "tool_name": "run_command"}}), flush=True)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": cid, "step_index": 3, "state": "DONE", "step_type": "agent_response", "text_delta": "C’est parti sur Windows !\\n"}}), flush=True)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": cid, "step_index": 4, "state": "DONE", "step_type": "agent_response", "text_delta": "Tâche terminée."}}), flush=True)
        print(json.dumps({"event": "result", "result": {"conversation_id": cid, "status": "SUCCESS", "response": "C’est parti sur Windows !\\nTâche terminée."}}), flush=True)
        """
        try Data(script.utf8).write(to: fakeAgy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let client = ChatableCLIClient(
            resolveExecutable: { $0 == .agy ? fakeAgy : nil },
            agyBrainDirectory: brainDir
        )
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var updates: [ChatableStreamUpdate] = []
            var outcome: ChatableTurnOutcome?
            func append(_ update: ChatableStreamUpdate) { lock.withLock { updates.append(update) } }
            func finish(_ result: ChatableTurnOutcome) { lock.withLock { outcome = result } }
            func snapshot() -> ([ChatableStreamUpdate], ChatableTurnOutcome?) { lock.withLock { (updates, outcome) } }
        }
        let recorder = Recorder()
        let done = expectation(description: "agy turn finished")

        let handle = client.runTurn(
            ChatableTurnRequest(agent: .agy, prompt: "Go", conversationID: nil, directory: root.path, connection: nil),
            onUpdate: { update in
                recorder.append(update)
            },
            onComplete: { result in
                recorder.finish(result)
                done.fulfill()
            }
        )
        _ = handle
        wait(for: [done], timeout: 5.0)

        let (recordedUpdates, finalOutcome) = recorder.snapshot()
        XCTAssertTrue(recordedUpdates.contains(.activity("En attente d’une tâche en arrière-plan…")))
        let streamedText = recordedUpdates.compactMap { update -> String? in
            if case .textDelta(let delta) = update { return delta }
            return nil
        }.joined()
        XCTAssertTrue(streamedText.contains("C’est parti sur Windows !"))
        XCTAssertTrue(streamedText.contains("Tâche terminée."))
        // Ensure the recovered fallback was NOT duplicated when agy later emitted step 3.
        let occurrences = streamedText.components(separatedBy: "C’est parti sur Windows !").count - 1
        XCTAssertEqual(occurrences, 1, "Fallback reply must not be duplicated: \(streamedText)")

        guard case .success(let result) = finalOutcome else {
            return XCTFail("Expected success outcome, got \(String(describing: finalOutcome))")
        }
        XCTAssertEqual(result.conversationID, cid)
        XCTAssertEqual(result.responseText.components(separatedBy: "C’est parti sur Windows !").count - 1, 1)
    }

    // MARK: - Bug #3: Windows SSH remote agents & CTO scope

    func testWindowsRemoteAgentPowerShellCommandBuildersAreCleanAndCurlyQuoteFree() throws {
        let request = ChatableTurnRequest(
            agent: .claude,
            prompt: "Crée le jeu",
            conversationID: "sess-123",
            directory: "C:\\Users\\rekta\\Projects\\Jeu1",
            connection: SSHConnection(name: "windows", host: "windows.invalid", projectsRoot: "~/Projects", platform: .windows),
            model: "sonnet",
            effort: "high"
        )
        let runCmd = WindowsRemoteAgentSupport.remoteRunCommand(for: request, runID: "run-abc-123", offset: 42, attachOnly: false)
        let cancelCmd = WindowsRemoteAgentSupport.remoteCancelCommand(runID: "run-abc-123")
        let uploadCmd = WindowsRemoteAgentSupport.uploadImageCommand(filename: "shot.png")
        let scopeCmd = WindowsRemoteAgentSupport.resolveRemoteScopeCommand(requestedPath: "Assets/Blender", rootDirectory: "C:\\Users\\rekta\\Projects\\Jeu1")
        let discoverCmd = WindowsRemoteAgentSupport.discoverRemoteProjectsCommand(rootDirectory: "C:\\Users\\rekta\\Projects")
        let guideCmd = WindowsRemoteAgentSupport.loadOrchestrationGuideCommand(rootDirectory: "C:\\Users\\rekta\\Projects\\Jeu1")
        let wtCmd = WindowsRemoteAgentSupport.createRemoteWorktreeCommand(
            targetDirectory: "C:\\Users\\rekta\\Projects\\Jeu1",
            tabID: UUID(),
            workerID: UUID(),
            branch: "cto/jeu1-12345678"
        )
        let availCmd = WindowsRemoteAgentSupport.agentAvailabilityCommand(statusCommands: ["claude": ["auth", "status"], "agy": ["models"]])
        let cfgCmd = WindowsRemoteAgentSupport.agentConfigCommand(for: .agy)
        let modelCmd = WindowsRemoteAgentSupport.workerModelReaderCommand(pythonScript: "print('{}')", arguments: ["claude:11111111-2222-3333-4444-555555555555"])
        let scanCmd = WindowsRemoteAgentSupport.scanFilesCommand(directory: "C:\\Users\\rekta\\Projects\\Jeu1")

        let curlyQuotes = CharacterSet(charactersIn: "\u{2018}\u{2019}\u{201A}\u{201B}")
        for cmd in [runCmd, cancelCmd, uploadCmd, scopeCmd, discoverCmd, guideCmd, wtCmd, availCmd, cfgCmd, modelCmd, scanCmd] {
            XCTAssertTrue(cmd.hasPrefix("powershell.exe -NoProfile -NonInteractive -EncodedCommand "))
            XCTAssertFalse(cmd.contains("export PATH"))
            let decoded = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(cmd))
            XCTAssertNil(decoded.rangeOfCharacter(from: curlyQuotes), "Curly quote found in PowerShell script")
        }

        let decodedRun = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(runCmd))
        XCTAssertTrue(decodedRun.contains("Win32_Process"))
        XCTAssertTrue(decodedRun.contains("__termia_remote_run_done__"))
        XCTAssertTrue(decodedRun.contains("Resolve-TermiaAgent"))

        let decodedCancel = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(cancelCmd))
        XCTAssertTrue(decodedCancel.contains("taskkill.exe"))
    }

    func testCTOProjectScopeResolvesWindowsTargetsAndSubpaths() throws {
        let connID = UUID()
        let winTarget = CTOScopeTarget(
            label: "windows:Jeu1",
            directory: "C:\\Users\\rekta\\Projects\\Jeu1",
            connectionID: connID,
            connectionName: "windows"
        )
        let macTarget = CTOScopeTarget(
            label: "termia",
            directory: "/Users/jeremy/Projects/termia"
        )

        XCTAssertEqual(winTarget.folderName, "Jeu1")
        XCTAssertEqual(winTarget.nameWithoutMachine, "Jeu1")
        XCTAssertTrue(winTarget.contains("C:\\Users\\rekta\\Projects\\Jeu1"))
        XCTAssertTrue(winTarget.contains("c:\\users\\rekta\\projects\\jeu1\\Assets\\Blender"))
        XCTAssertTrue(winTarget.contains("C:/Users/rekta/Projects/Jeu1/GDD.md"))
        XCTAssertFalse(winTarget.contains("C:\\Users\\rekta\\Projects\\Jeu1\\..\\Secret"))
        XCTAssertFalse(winTarget.contains("C:\\Users\\rekta\\Projects\\Jeu10"))

        let resolvedByAbs = try CTOProjectScope.resolve(
            path: "C:\\Users\\rekta\\Projects\\Jeu1\\Assets",
            targetID: nil,
            connectionID: nil,
            targets: [winTarget, macTarget]
        )
        XCTAssertEqual(resolvedByAbs.target.id, winTarget.id)
        XCTAssertEqual(resolvedByAbs.subpath, "C:\\Users\\rekta\\Projects\\Jeu1\\Assets")

        let resolvedByLabel = try CTOProjectScope.resolve(
            path: "windows:Jeu1/Assets",
            targetID: nil,
            connectionID: nil,
            targets: [winTarget, macTarget]
        )
        XCTAssertEqual(resolvedByLabel.target.id, winTarget.id)
        XCTAssertEqual(resolvedByLabel.subpath, "Assets")

        let tabState = ChatableTabState(directory: "C:\\Users\\rekta\\Projects\\Jeu1", agent: .claude)
        XCTAssertEqual(tabState.folderName, "Jeu1")
    }

    func testChatableCLIClientExecutesWindowsRemoteTurnUsingPowerShellEvenWithAutoPlatform() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("win-remote-turn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Fake ssh binary that verifies it receives a PowerShell EncodedCommand and emits Claude NDJSON + done sentinel.
        let fakeSSH = root.appendingPathComponent("fake-ssh.py")
        let script = """
        #!/usr/bin/env python3
        import json, sys
        remote_cmd = sys.argv[-1]
        if not remote_cmd.startswith("powershell.exe -NoProfile -NonInteractive -EncodedCommand "):
            print("Expected PowerShell EncodedCommand, got: " + remote_cmd[:80], file=sys.stderr)
            raise SystemExit(2)
        _ = sys.stdin.read()
        print(json.dumps({"type": "system", "subtype": "init", "session_id": "win-sess-1", "model": "claude-sonnet-4-6"}), flush=True)
        print(json.dumps({"type": "stream_event", "session_id": "win-sess-1", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Jeu1 pret sur Windows"}}}), flush=True)
        print(json.dumps({"type": "result", "session_id": "win-sess-1", "is_error": False, "result": "Jeu1 pret sur Windows"}), flush=True)
        print(json.dumps({"__termia_remote_run_done__": True, "exit_code": 0, "stderr": "", "missing": False}), flush=True)
        """
        try Data(script.utf8).write(to: fakeSSH)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)

        // Mirrors Jeremy's real workspace.json: platform = .auto, projectsRoot = "~/Projects", target directory = C:\Users\rekta\Projects\Jeu1.
        let winConnection = SSHConnection(
            name: "windows",
            host: "windows.invalid",
            user: "rekta",
            projectsRoot: "~/Projects",
            platform: .auto
        )
        let client = ChatableCLIClient(
            sshProcessFactory: { _, remoteCmd in
                (fakeSSH, [remoteCmd])
            }
        )

        final class OutcomeBox: @unchecked Sendable {
            private let lock = NSLock()
            var outcome: ChatableTurnOutcome?
            func set(_ value: ChatableTurnOutcome) { lock.withLock { outcome = value } }
            func get() -> ChatableTurnOutcome? { lock.withLock { outcome } }
        }
        let done = expectation(description: "Windows remote turn finished")
        let box = OutcomeBox()

        let handle = client.runTurn(
            ChatableTurnRequest(
                agent: .claude,
                prompt: "Build Jeu1",
                conversationID: nil,
                directory: "C:\\Users\\rekta\\Projects\\Jeu1",
                connection: winConnection
            ),
            onUpdate: { _ in },
            onComplete: { result in
                box.set(result)
                done.fulfill()
            }
        )
        _ = handle
        wait(for: [done], timeout: 5.0)

        let finalOutcome = box.get()
        guard case .success(let result) = finalOutcome else {
            return XCTFail("Expected Windows remote turn to succeed, got \(String(describing: finalOutcome))")
        }
        XCTAssertEqual(result.conversationID, "win-sess-1")
        XCTAssertEqual(result.responseText, "Jeu1 pret sur Windows")
    }
}

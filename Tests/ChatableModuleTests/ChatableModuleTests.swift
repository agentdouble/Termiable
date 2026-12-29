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
        // Start of input, newline, and punctuation boundaries
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "@", caretLocation: 1),
            .file(query: "", range: NSRange(location: 0, length: 1))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "@term", caretLocation: 5),
            .file(query: "term", range: NSRange(location: 0, length: 5))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "Bonjour,\n@for", caretLocation: 13),
            .file(query: "for", range: NSRange(location: 9, length: 4))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "Voir,@bref", caretLocation: 10),
            .file(query: "bref", range: NSRange(location: 5, length: 5))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "(@ter", caretLocation: 5),
            .file(query: "ter", range: NSRange(location: 1, length: 4))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "projet:@mar", caretLocation: 11),
            .file(query: "mar", range: NSRange(location: 7, length: 4))
        )
        // Must not trigger inside emails, identifiers, or repeated '@'
        XCTAssertNil(ChatableAutocompleteParser.activeTrigger(in: "test@example.com", caretLocation: 16))
        XCTAssertNil(ChatableAutocompleteParser.activeTrigger(in: "user1@domain", caretLocation: 12))
        XCTAssertNil(ChatableAutocompleteParser.activeTrigger(in: "foo_@bar", caretLocation: 8))
        XCTAssertNil(ChatableAutocompleteParser.activeTrigger(in: "@@termia", caretLocation: 8))
    }

    func testCTOProjectMentionCatalogFiltersRanksAndFormatsMentions() {
        let radisID = UUID()
        let agentiaID = UUID()
        let targets: [CTOScopeTarget] = [
            CTOScopeTarget(label: "termia", directory: "/Users/jeremy/Projets/termia"),
            CTOScopeTarget(label: "radis:formable", directory: "/Users/radis/Projets/formable", connectionID: radisID, connectionName: "radis"),
            CTOScopeTarget(label: "radis:marcelina", directory: "/Users/radis/Projets/marcelina", connectionID: radisID, connectionName: "radis"),
            CTOScopeTarget(label: "agentia:lumiable", directory: "/home/agentia/Projects/lumiable", connectionID: agentiaID, connectionName: "agentia"),
            CTOScopeTarget(label: "Mon Projet", directory: "/Users/jeremy/Projets/Mon Projet"),
        ]

        let projects = ChatableProjectMentionCatalog.projects(targets: targets, projectsOnly: true)
        XCTAssertEqual(projects.map(\.name), ["termia", "formable", "marcelina", "lumiable", "Mon Projet"])
        XCTAssertNil(projects[0].machineLabel)
        XCTAssertEqual(projects[1].machineLabel, "radis")
        XCTAssertEqual(projects[3].machineLabel, "agentia")
        XCTAssertEqual(projects[0].mentionToken, "@termia")
        XCTAssertEqual(projects[1].mentionToken, "@formable")
        XCTAssertEqual(projects[4].mentionToken, "@\"Mon Projet\"")

        // Empty query preserves enabled project order
        XCTAssertEqual(ChatableProjectMentionCatalog.filter(projects, query: "").map(\.name), ["termia", "formable", "marcelina", "lumiable", "Mon Projet"])

        // Prefix match on project name
        XCTAssertEqual(ChatableProjectMentionCatalog.filter(projects, query: "for").map(\.name), ["formable"])

        // Machine name filtering returns remote projects on that machine
        XCTAssertEqual(ChatableProjectMentionCatalog.filter(projects, query: "rad").map(\.name), ["formable", "marcelina"])

        // Case-insensitive substring match
        XCTAssertEqual(ChatableProjectMentionCatalog.filter(projects, query: "ABLE").map(\.name), ["formable", "lumiable"])

        // Non-matching query returns empty
        XCTAssertTrue(ChatableProjectMentionCatalog.filter(projects, query: "zzzz").isEmpty)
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
        let attachCmd = WindowsRemoteAgentSupport.remoteRunCommand(for: request, runID: "run-abc-123", offset: 42, attachOnly: true)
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
        for cmd in [runCmd, attachCmd, cancelCmd, uploadCmd, scopeCmd, discoverCmd, guideCmd, wtCmd, availCmd, cfgCmd, modelCmd, scanCmd] {
            XCTAssertTrue(cmd.hasPrefix("powershell.exe -NoProfile -NonInteractive -EncodedCommand "))
            XCTAssertFalse(cmd.contains("export PATH"))
            XCTAssertLessThanOrEqual(
                cmd.count,
                WindowsRemoteShell.maxCommandLength,
                "Windows SSH command exceeded safe cmd.exe/CreateProcess limit (\(cmd.count) chars)"
            )
            let decoded = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(cmd))
            XCTAssertNil(decoded.rangeOfCharacter(from: curlyQuotes), "Curly quote found in PowerShell script")
        }

        let decodedRun = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(runCmd))
        XCTAssertTrue(decodedRun.contains("Win32_Process"))
        XCTAssertTrue(decodedRun.contains("Resolve-TermiaAgent"))
        XCTAssertTrue(decodedRun.contains(WindowsRemoteAgentSupport.workerStdinPrefix))

        let decodedAttach = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(attachCmd))
        XCTAssertFalse(decodedAttach.contains("Win32_Process"), "Attach command must stay lean and never spawn a worker")
        XCTAssertFalse(decodedAttach.contains("Resolve-TermiaAgent"))
        XCTAssertTrue(decodedAttach.contains("__termia_remote_run_started__"))
        XCTAssertTrue(decodedAttach.contains("__termia_remote_run_done__"))
        XCTAssertTrue(decodedAttach.contains("$offset = [int64]42"))

        let samplePrompt = "Ligne 1\nLigne 2 avec accents éàç et 'quotes'"
        let stdinPayload = String(
            decoding: WindowsRemoteAgentSupport.remoteRunStdinData(
                for: request,
                remoteImagePaths: ["C:\\Users\\rekta\\shot.png"],
                prompt: samplePrompt
            ),
            as: UTF8.self
        )
        let firstNewline = try XCTUnwrap(stdinPayload.firstIndex(of: "\n"))
        let headerLine = String(stdinPayload[..<firstNewline])
        XCTAssertTrue(headerLine.hasPrefix(WindowsRemoteAgentSupport.workerStdinPrefix))
        let metaJSON = String(headerLine.dropFirst(WindowsRemoteAgentSupport.workerStdinPrefix.count))
        let metaObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(metaJSON.utf8)) as? [String: Any])
        XCTAssertEqual(metaObj["agent"] as? String, "claude")
        XCTAssertEqual(metaObj["directory"] as? String, "C:\\Users\\rekta\\Projects\\Jeu1")
        XCTAssertEqual(metaObj["model"] as? String, "sonnet")
        XCTAssertEqual(metaObj["effort"] as? String, "high")
        XCTAssertEqual(metaObj["images"] as? [String], ["C:\\Users\\rekta\\shot.png"])
        let workerB64 = try XCTUnwrap(metaObj["worker_b64"] as? String)
        let decodedWorker = String(decoding: try XCTUnwrap(Data(base64Encoded: workerB64)), as: UTF8.self)
        XCTAssertTrue(decodedWorker.contains("ConvertTo-Win32Arg"))
        XCTAssertNil(decodedWorker.rangeOfCharacter(from: curlyQuotes))
        let tailB64 = try XCTUnwrap(metaObj["tail_b64"] as? String)
        let decodedTail = String(decoding: try XCTUnwrap(Data(base64Encoded: tailB64)), as: UTF8.self)
        XCTAssertTrue(decodedTail.contains("__termia_remote_run_started__"))
        XCTAssertTrue(decodedTail.contains("__termia_remote_run_done__"))
        XCTAssertNil(decodedTail.rangeOfCharacter(from: curlyQuotes))
        XCTAssertEqual(String(stdinPayload[stdinPayload.index(after: firstNewline)...]), samplePrompt)

        let decodedCancel = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(cancelCmd))
        XCTAssertTrue(decodedCancel.contains("taskkill.exe"))
        XCTAssertTrue(decodedCancel.contains("spawn.json"))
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

    func testWindowsRemoteTurnReconnectsMidStreamAndCatchesUpFinishedWorkerWithoutLoss() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("win-reconnect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fakeSSH = root.appendingPathComponent("fake-win-ssh.py")
        let line1 = #"{"type":"system","subtype":"init","session_id":"win-sess-42","model":"claude-sonnet-4-6"}"# + "\n"
        let line2 = #"{"type":"stream_event","session_id":"win-sess-42","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Partie 1. "}}}"# + "\n"
        let line3 = #"{"type":"stream_event","session_id":"win-sess-42","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Partie 2 terminee pendant la coupure."}}}"# + "\n"
        let line4 = #"{"type":"result","session_id":"win-sess-42","is_error":false,"result":"Partie 1. Partie 2 terminee pendant la coupure."}"# + "\n"
        let expectedOffsetAfterAttempt1 = line1.utf8.count + line2.utf8.count

        // Simulates a Windows OpenSSH host:
        // - Attempt 1 (start): verifies framed worker stdin + short EncodedCommand, emits started + lines 1..2, then drops SSH (255).
        // - Attempt 2 (attach at exact byte offset): emits started sentinel (clearing reconnect banner), then drops SSH (255) while worker completes.
        // - Attempt 3 (attach at same byte offset): replays lines 3..4 written during outage + done sentinel.
        let pyScript = """
        #!/usr/bin/env python3
        import json, sys

        attempt = int(sys.argv[1])
        is_attach = (sys.argv[2] == "1")
        offset = int(sys.argv[3])
        cmd_len = int(sys.argv[4])

        if cmd_len > \(WindowsRemoteShell.maxCommandLength):
            print("exec request failed on channel 0", file=sys.stderr, flush=True)
            raise SystemExit(255)

        stream_bytes = (\(String(reflecting: line1 + line2 + line3 + line4))).encode("utf-8")

        if attempt == 1:
            stdin_data = sys.stdin.read()
            if not stdin_data.startswith("\(WindowsRemoteAgentSupport.workerStdinPrefix)") or "\\nBuild Jeu1" not in stdin_data:
                print("Missing framed worker payload on stdin", file=sys.stderr, flush=True)
                raise SystemExit(2)
            if is_attach:
                print("Expected start mode on attempt 1", file=sys.stderr, flush=True)
                raise SystemExit(2)
            print(json.dumps({"__termia_remote_run_started__": True}), flush=True)
            sys.stdout.buffer.write(stream_bytes[:\(expectedOffsetAfterAttempt1)])
            sys.stdout.buffer.flush()
            print("client_loop: send disconnect: Broken pipe", file=sys.stderr, flush=True)
            raise SystemExit(255)

        if not is_attach:
            print("Expected attachOnly mode on reconnect", file=sys.stderr, flush=True)
            raise SystemExit(2)
        if offset != \(expectedOffsetAfterAttempt1):
            print(f"Unexpected offset {offset}, expected \(expectedOffsetAfterAttempt1)", file=sys.stderr, flush=True)
            raise SystemExit(2)

        if attempt == 2:
            print(json.dumps({"__termia_remote_run_started__": True}), flush=True)
            print("Connection reset by peer", file=sys.stderr, flush=True)
            raise SystemExit(255)

        print(json.dumps({"__termia_remote_run_started__": True}), flush=True)
        sys.stdout.buffer.write(stream_bytes[offset:])
        sys.stdout.buffer.flush()
        print(json.dumps({"__termia_remote_run_done__": True, "exit_code": 0, "stderr": "", "missing": False}), flush=True)
        """
        try Data(pyScript.utf8).write(to: fakeSSH)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)

        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var attempts = 0
            var activities: [String?] = []
            var streamedText = ""
            var outcome: ChatableTurnOutcome?

            func nextAttempt() -> Int { lock.withLock { attempts += 1; return attempts } }
            func recordUpdate(_ update: ChatableStreamUpdate) {
                lock.withLock {
                    switch update {
                    case .activity(let label): activities.append(label)
                    case .textDelta(let delta): streamedText.append(delta)
                    default: break
                    }
                }
            }
            func setOutcome(_ value: ChatableTurnOutcome) { lock.withLock { outcome = value } }
            func snapshot() -> (attempts: Int, activities: [String?], text: String, outcome: ChatableTurnOutcome?) {
                lock.withLock { (attempts, activities, streamedText, outcome) }
            }
        }

        let recorder = Recorder()
        let winConnection = SSHConnection(name: "windows", host: "windows.invalid", user: "rekta", projectsRoot: "~/Projects", platform: .auto)
        let client = ChatableCLIClient(
            sshProcessFactory: { _, remoteCmd in
                let attempt = recorder.nextAttempt()
                let decoded = WindowsRemoteShell.decodeEncodedCommand(remoteCmd) ?? ""
                let isAttach = !decoded.contains("Win32_Process")
                var offset = 0
                if let range = decoded.range(of: "$offset = [int64]"),
                   let end = decoded[range.upperBound...].firstIndex(of: "\n") {
                    offset = Int(decoded[range.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                }
                return (fakeSSH, [String(attempt), isAttach ? "1" : "0", String(offset), String(remoteCmd.count)])
            },
            remoteCancelExecutor: { _, _ in },
            reconnectDelays: [0.02, 0.02]
        )

        let done = expectation(description: "Windows reconnect turn completed")
        let handle = client.runTurn(
            ChatableTurnRequest(
                agent: .claude,
                prompt: "Build Jeu1",
                conversationID: nil,
                directory: "C:\\Users\\rekta\\Projects\\Jeu1",
                connection: winConnection
            ),
            onUpdate: { recorder.recordUpdate($0) },
            onComplete: {
                recorder.setOutcome($0)
                done.fulfill()
            }
        )
        _ = handle
        wait(for: [done], timeout: 5.0)

        let snap = recorder.snapshot()
        XCTAssertEqual(snap.attempts, 3)
        XCTAssertTrue(snap.activities.contains(where: { $0?.contains("Connexion coupée") == true }))
        // Reconnect banner must be cleared when __termia_remote_run_started__ arrives on re-attach.
        XCTAssertTrue(snap.activities.contains(nil))
        XCTAssertEqual(snap.text, "Partie 1. Partie 2 terminee pendant la coupure.")
        guard case .success(let result) = snap.outcome else {
            return XCTFail("Expected success after Windows catch-up, got \(String(describing: snap.outcome))")
        }
        XCTAssertEqual(result.conversationID, "win-sess-42")
        XCTAssertEqual(result.responseText, "Partie 1. Partie 2 terminee pendant la coupure.")
    }

    func testWindowsRemoteTurnSwitchesToAttachOnlyAfterEarlyDropBeforeFirstAgentOutput() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("win-early-drop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fakeSSH = root.appendingPathComponent("fake-early-drop.py")
        let pyScript = """
        #!/usr/bin/env python3
        import json, sys
        attempt = int(sys.argv[1])
        is_attach = (sys.argv[2] == "1")
        if attempt == 1:
            _ = sys.stdin.read()
            print(json.dumps({"__termia_remote_run_started__": True}), flush=True)
            print("Connection closed by remote host", file=sys.stderr, flush=True)
            raise SystemExit(255)
        if not is_attach:
            print("Must switch to attachOnly after started sentinel", file=sys.stderr, flush=True)
            raise SystemExit(2)
        print(json.dumps({"__termia_remote_run_started__": True}), flush=True)
        print(json.dumps({"event": "init", "conversation_id": "agy-win-1"}), flush=True)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "agy-win-1", "step_type": "agent_response", "text_delta": "Reprise OK"}}), flush=True)
        print(json.dumps({"event": "result", "result": {"conversation_id": "agy-win-1", "status": "SUCCESS", "response": "Reprise OK"}}), flush=True)
        print(json.dumps({"__termia_remote_run_done__": True, "exit_code": 0, "stderr": "", "missing": False}), flush=True)
        """
        try Data(pyScript.utf8).write(to: fakeSSH)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)

        final class StateBox: @unchecked Sendable {
            private let lock = NSLock()
            var attempts = 0
            var outcome: ChatableTurnOutcome?
            func nextAttempt() -> Int { lock.withLock { attempts += 1; return attempts } }
            func setOutcome(_ value: ChatableTurnOutcome) { lock.withLock { outcome = value } }
            func snapshot() -> (attempts: Int, outcome: ChatableTurnOutcome?) { lock.withLock { (attempts, outcome) } }
        }
        let state = StateBox()
        let done = expectation(description: "Early drop recovered via attachOnly")

        let client = ChatableCLIClient(
            sshProcessFactory: { _, remoteCmd in
                let attempt = state.nextAttempt()
                let decoded = WindowsRemoteShell.decodeEncodedCommand(remoteCmd) ?? ""
                let isAttach = !decoded.contains("Win32_Process")
                return (fakeSSH, [String(attempt), isAttach ? "1" : "0"])
            },
            remoteCancelExecutor: { _, _ in },
            reconnectDelays: [0.02]
        )

        let handle = client.runTurn(
            ChatableTurnRequest(
                agent: .agy,
                prompt: "Go",
                conversationID: nil,
                directory: "C:\\Users\\rekta\\Projects\\Jeu1",
                connection: SSHConnection(name: "windows", host: "windows.invalid", platform: .windows)
            ),
            onUpdate: { _ in },
            onComplete: { result in
                state.setOutcome(result)
                done.fulfill()
            }
        )
        _ = handle
        wait(for: [done], timeout: 5.0)

        let snap = state.snapshot()
        XCTAssertEqual(snap.attempts, 2)
        guard case .success(let result) = snap.outcome else {
            return XCTFail("Expected success, got \(String(describing: snap.outcome))")
        }
        XCTAssertEqual(result.conversationID, "agy-win-1")
        XCTAssertEqual(result.responseText, "Reprise OK")
    }

    func testWindowsRemoteTurnReattachesToFinishedOrMissingRunAndFailsFastOnExecRejection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("win-reattach-edge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fakeSSH = root.appendingPathComponent("fake-edge.py")
        let pyScript = """
        #!/usr/bin/env python3
        import json, sys
        mode = sys.argv[1]
        is_attach = (sys.argv[2] == "1")
        if mode == "exec_fail":
            print("exec request failed on channel 0", file=sys.stderr, flush=True)
            raise SystemExit(255)
        if not is_attach:
            print("Expected attachOnly when runID is provided", file=sys.stderr, flush=True)
            raise SystemExit(2)
        if mode == "missing":
            print(json.dumps({"__termia_remote_run_done__": True, "exit_code": 1, "stderr": "La session distante n'existe plus sur cette machine.", "missing": True}), flush=True)
            raise SystemExit(0)
        print(json.dumps({"__termia_remote_run_started__": True}), flush=True)
        print(json.dumps({"event": "init", "conversation_id": "agy-finished"}), flush=True)
        print(json.dumps({"event": "step_update", "step_update": {"conversation_id": "agy-finished", "step_type": "agent_response", "text_delta": "Travail termine hors ligne."}}), flush=True)
        print(json.dumps({"event": "result", "result": {"conversation_id": "agy-finished", "status": "SUCCESS", "response": "Travail termine hors ligne."}}), flush=True)
        print(json.dumps({"__termia_remote_run_done__": True, "exit_code": 0, "stderr": "", "missing": False}), flush=True)
        """
        try Data(pyScript.utf8).write(to: fakeSSH)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)

        let winConn = SSHConnection(name: "windows", host: "windows.invalid", platform: .windows)

        final class CaseBox: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            var outcome: ChatableTurnOutcome?
            func increment() { lock.withLock { count += 1 } }
            func setOutcome(_ value: ChatableTurnOutcome) { lock.withLock { outcome = value } }
            func snapshot() -> (Int, ChatableTurnOutcome?) { lock.withLock { (count, outcome) } }
        }

        func runCase(mode: String, runID: String?) -> (attempts: Int, outcome: ChatableTurnOutcome?) {
            let box = CaseBox()
            let exp = expectation(description: "case \(mode)")
            let client = ChatableCLIClient(
                sshProcessFactory: { _, remoteCmd in
                    box.increment()
                    let decoded = WindowsRemoteShell.decodeEncodedCommand(remoteCmd) ?? ""
                    let isAttach = !decoded.contains("Win32_Process")
                    return (fakeSSH, [mode, isAttach ? "1" : "0"])
                },
                remoteCancelExecutor: { _, _ in },
                reconnectDelays: [0.02]
            )
            let handle = client.runTurn(
                ChatableTurnRequest(
                    agent: .agy,
                    prompt: runID == nil ? "Go" : "",
                    conversationID: nil,
                    directory: "C:\\Users\\rekta\\Projects\\Jeu1",
                    connection: winConn,
                    runID: runID
                ),
                onUpdate: { _ in },
                onComplete: { result in
                    box.setOutcome(result)
                    exp.fulfill()
                }
            )
            _ = handle
            wait(for: [exp], timeout: 5.0)
            return box.snapshot()
        }

        // 1. Re-attach to already-finished worker recovers full output & success
        let finished = runCase(mode: "finished", runID: "6bc72a96-97b9-4574-a64b-e6479d473304")
        XCTAssertEqual(finished.attempts, 1)
        if case .success(let res) = finished.outcome {
            XCTAssertEqual(res.conversationID, "agy-finished")
            XCTAssertEqual(res.responseText, "Travail termine hors ligne.")
        } else {
            XCTFail("Expected success on finished re-attach, got \(String(describing: finished.outcome))")
        }

        // 2. Re-attach to missing remote run fails cleanly on attempt 1
        let missing = runCase(mode: "missing", runID: "02ff878e-2eef-44da-a6a5-07dbc27b453b")
        XCTAssertEqual(missing.attempts, 1)
        if case .failure(let msg) = missing.outcome {
            XCTAssertTrue(msg.contains("n'existe plus"))
        } else {
            XCTFail("Expected failure on missing run, got \(String(describing: missing.outcome))")
        }

        // 3. OpenSSH exec rejection fails fast on attempt 1 instead of looping infinitely
        let execFail = runCase(mode: "exec_fail", runID: nil)
        XCTAssertEqual(execFail.attempts, 1)
        if case .failure(let msg) = execFail.outcome {
            XCTAssertTrue(msg.lowercased().contains("exec request failed"))
        } else {
            XCTFail("Expected failure on exec rejection, got \(String(describing: execFail.outcome))")
        }
    }

    /// Opt-in live verification against a real Windows OpenSSH host (`TERMISH_TEST_WINDOWS_SSH_HOST=windows`).
    /// Verifies compressed `-EncodedCommand` (`DeflateStream`) execution, `attachOnly` missing-run handling,
    /// `start` stdin framing, and byte-offset catch-up of a completed remote run without touching user projects.
    func testLiveWindowsRemoteRunAttachAndCatchUpOptIn() throws {
        guard let host = ProcessInfo.processInfo.environment["TERMISH_TEST_WINDOWS_SSH_HOST"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            throw XCTSkip("Set TERMISH_TEST_WINDOWS_SSH_HOST to run live Windows SSH remote-run test.")
        }
        let user = ProcessInfo.processInfo.environment["TERMISH_TEST_WINDOWS_SSH_USER"] ?? ""
        let conn = try SSHConnection(name: "windows-live", host: host, user: user, platform: .windows).validated()
        let tempRunID = "termia-test-\(UUID().uuidString.lowercased())"

        defer {
            let cleanup = """
            $d = Join-Path (Join-Path $HOME '.local\\state\\termish\\chatable-runs') '\(tempRunID)'
            if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
            """
            _ = try? RemoteExecution.runPowerShell(conn, script: cleanup, timeout: 10)
        }

        // 1. Attach to a missing run ID must execute cleanly via DeflateStream and emit missing=true sentinel.
        let req = ChatableTurnRequest(
            agent: .claude,
            prompt: "ping",
            conversationID: nil,
            directory: "C:\\Windows\\Temp",
            connection: conn
        )
        let missingAttachCmd = WindowsRemoteAgentSupport.remoteRunCommand(for: req, runID: tempRunID, offset: 0, attachOnly: true)
        let missingOut = try RemoteExecution.runRaw(conn, command: missingAttachCmd, timeout: 15)
        let missingLine = String(decoding: missingOut, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
            .last ?? ""
        let missingSentinel = try XCTUnwrap(
            ChatableCLIClient.parseRemoteRunDoneSentinel(Data(missingLine.utf8)),
            "Expected done sentinel from Windows attachOnly, got: \(missingLine)"
        )
        XCTAssertTrue(missingSentinel.missing)
        XCTAssertEqual(missingSentinel.exitCode, 1)

        // 2. Start command against a non-existent folder validates DeflateStream + stdin framing + clean exit 1.
        let badDirReq = ChatableTurnRequest(
            agent: .claude,
            prompt: "hello",
            conversationID: nil,
            directory: "C:\\termia-nonexistent-\(UUID().uuidString)",
            connection: conn
        )
        let startCmd = WindowsRemoteAgentSupport.remoteRunCommand(for: badDirReq, runID: tempRunID, offset: 0, attachOnly: false)
        let startInput = WindowsRemoteAgentSupport.remoteRunStdinData(for: badDirReq, prompt: "hello")
        XCTAssertThrowsError(try RemoteExecution.runRaw(conn, command: startCmd, timeout: 15, input: startInput)) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("Dossier introuvable"),
                "Expected clean Dossier introuvable error, got: \(error.localizedDescription)"
            )
        }

        // 3. Seed a completed run directory and verify byte-offset catch-up via attachOnly + ChatableCLIClient.
        let line1 = #"{"type":"system","subtype":"init","session_id":"live-win-1","model":"claude-sonnet-4-6"}"# + "\n"
        let line2 = #"{"type":"stream_event","session_id":"live-win-1","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Rattrapage Windows OK"}}}"# + "\n"
        let line3 = #"{"type":"result","session_id":"live-win-1","is_error":false,"result":"Rattrapage Windows OK"}"# + "\n"
        let stdoutB64 = Data((line1 + line2 + line3).utf8).base64EncodedString()
        let seedScript = """
        $u8 = [System.Text.UTF8Encoding]::new($false)
        $d = Join-Path (Join-Path $HOME '.local\\state\\termish\\chatable-runs') '\(tempRunID)'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $d 'stdout.jsonl'), [System.Convert]::FromBase64String('\(stdoutB64)'))
        [System.IO.File]::WriteAllText((Join-Path $d 'stderr.log'), '', $u8)
        [System.IO.File]::WriteAllText((Join-Path $d 'done.json'), '{"exit_code":0,"cancelled":false,"finished_at":1}', $u8)
        """
        _ = try RemoteExecution.runPowerShell(conn, script: seedScript, timeout: 15)

        let catchUpOffset = Int64(line1.utf8.count)
        let done = expectation(description: "live Windows catch-up finished")
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var outcome: ChatableTurnOutcome?
            func set(_ v: ChatableTurnOutcome) { lock.withLock { outcome = v } }
            func get() -> ChatableTurnOutcome? { lock.withLock { outcome } }
        }
        let box = Box()
        let liveClient = ChatableCLIClient(reconnectDelays: [0.2])
        let handle = liveClient.runTurn(
            ChatableTurnRequest(
                agent: .claude,
                prompt: "",
                conversationID: "live-win-1",
                directory: "C:\\Windows\\Temp",
                connection: conn,
                runID: tempRunID,
                resumeOffset: catchUpOffset
            ),
            onUpdate: { _ in },
            onComplete: { result in
                box.set(result)
                done.fulfill()
            }
        )
        _ = handle
        wait(for: [done], timeout: 20.0)

        guard case .success(let result) = box.get() else {
            return XCTFail("Expected live Windows catch-up success, got \(String(describing: box.get()))")
        }
        XCTAssertEqual(result.conversationID, "live-win-1")
        XCTAssertEqual(result.responseText, "Rattrapage Windows OK")
    }
}

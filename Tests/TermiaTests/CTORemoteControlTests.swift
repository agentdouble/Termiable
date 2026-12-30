import AppKit
import AVFoundation
import XCTest
import MimpliControlCore
@testable import Termia
@testable import ChatableModule

private final class RemoteCTOTurnHandle: ChatableTurnHandle, @unchecked Sendable {
    var cancelled = false
    var onCancel: (() -> Void)?
    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        onCancel?()
    }
}

private final class StubRemoteCTOClient: ChatableAgentRunning, @unchecked Sendable {
    struct Entry {
        let request: ChatableTurnRequest
        let handle: RemoteCTOTurnHandle
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func request(at index: Int) -> ChatableTurnRequest? {
        lock.lock()
        defer { lock.unlock() }
        return entries.indices.contains(index) ? entries[index].request : nil
    }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let handle = RemoteCTOTurnHandle()
        lock.lock()
        entries.append(Entry(request: request, handle: handle, onUpdate: onUpdate, onComplete: onComplete))
        lock.unlock()
        handle.onCancel = { onComplete(.cancelled) }
        return handle
    }

    func emit(index: Int, _ update: ChatableStreamUpdate) {
        lock.lock()
        let entry = entries[index]
        lock.unlock()
        entry.onUpdate(update)
    }

    func complete(index: Int, _ outcome: ChatableTurnOutcome) {
        lock.lock()
        let entry = entries[index]
        lock.unlock()
        entry.onComplete(outcome)
    }
}

final class CTORemoteControlTests: XCTestCase {
    @MainActor func testRemoteCTOStateSendStopAndProjectToggle() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-remote-control-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let projectDir = root.appendingPathComponent("AppAlpha", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "Termiable.CTORemoteControlTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let project = WorkspaceProject(path: projectDir.path)
        let radis = SSHConnection(name: "radis", host: "radis.local", projectsRoot: "~/Projects")
        let remoteProject = WorkspaceProject(path: "~/Projects/factory", connectionID: radis.id)
        var initial = WorkspaceDocument()
        initial.connections = [radis]
        initial.projects = [project, remoteProject]

        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(initial)

        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        let ctoView = controller.ctoChatView()
        let stub = StubRemoteCTOClient()
        ctoView.agentClient = stub

        // 1. Initial CTO state includes project sections across Ce Mac and radis.
        let initialState = try await controller.performControl("mimpli_cto_state", arguments: [:])
        XCTAssertEqual(initialState["running"] as? Bool, false)
        XCTAssertEqual(initialState["enabled_projects_count"] as? Int, 0)
        let sections = try XCTUnwrap(initialState["project_sections"] as? [[String: Any]])
        XCTAssertEqual(sections.count, 2)
        XCTAssertEqual(sections[0]["is_local"] as? Bool, true)
        XCTAssertEqual(sections[1]["title"] as? String, "radis")

        // 2. Enable local project via mimpli_cto_project_toggle.
        let toggledOn = try await controller.performControl("mimpli_cto_project_toggle", arguments: [
            "target_id": project.id.uuidString,
            "enabled": true,
        ])
        XCTAssertEqual(toggledOn["enabled"] as? Bool, true)
        XCTAssertEqual(toggledOn["enabled_projects_count"] as? Int, 1)

        // Idempotent enable does not turn it back off.
        let stillOn = try await controller.performControl("mimpli_cto_project_toggle", arguments: [
            "target_id": project.id.uuidString,
            "enabled": true,
        ])
        XCTAssertEqual(stillOn["enabled"] as? Bool, true)
        XCTAssertEqual(stillOn["enabled_projects_count"] as? Int, 1)

        // 3. Send a prompt remotely and verify live streaming text appears in mimpli_cto_state.
        let sent = try await controller.performControl("mimpli_cto_send", arguments: [
            "prompt": "Fais le point sur AppAlpha",
        ])
        XCTAssertEqual(sent["accepted"] as? Bool, true)
        XCTAssertEqual(sent["running"] as? Bool, true)
        XCTAssertEqual(stub.count, 1)

        stub.emit(index: 0, .activity("Lecture de AppAlpha"))
        stub.emit(index: 0, .textDelta("Tout est prêt sur AppAlpha."))
        try await Task.sleep(for: .milliseconds(60))

        let liveState = try await controller.performControl("mimpli_cto_state", arguments: ["limit": 20])
        XCTAssertEqual(liveState["running"] as? Bool, true)
        XCTAssertEqual(liveState["streaming_activity"] as? String, "Lecture de AppAlpha")
        let messages = try XCTUnwrap(liveState["messages"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(messages.count, 2)
        XCTAssertEqual(messages.first?["role"] as? String, "user")
        XCTAssertEqual(messages.first?["text"] as? String, "Fais le point sur AppAlpha")
        XCTAssertEqual(messages.last?["role"] as? String, "assistant")
        XCTAssertEqual(messages.last?["is_streaming"] as? Bool, true)
        XCTAssertEqual(messages.last?["text"] as? String, "Tout est prêt sur AppAlpha.")

        // 4. Queue a second prompt while running.
        let queued = try await controller.performControl("mimpli_cto_send", arguments: [
            "prompt": "Lance les tests ensuite",
        ])
        XCTAssertEqual(queued["queued_count"] as? Int, 1)

        // 5. Stop active turn remotely.
        let stopped = try await controller.performControl("mimpli_cto_stop", arguments: [:])
        XCTAssertEqual(stopped["running"] as? Bool, false)

        // 6. Toggle project back off.
        let toggledOff = try await controller.performControl("mimpli_cto_project_toggle", arguments: [
            "target_id": project.id.uuidString,
        ])
        XCTAssertEqual(toggledOff["enabled"] as? Bool, false)
        XCTAssertEqual(toggledOff["enabled_projects_count"] as? Int, 0)
    }
    @MainActor private func withCTO(
        _ body: (WorkspaceController, ChatableView, StubRemoteCTOClient, URL) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-remote-images-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Termiable.CTORemoteControlTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(WorkspaceDocument())
        let controller = WorkspaceController(settings: TermiaSettings(defaults: defaults), store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }
        let ctoView = controller.ctoChatView()
        let stub = StubRemoteCTOClient()
        ctoView.agentClient = stub
        try await body(controller, ctoView, stub, root)
    }

    private func writeImage(_ url: URL) throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    @MainActor func testRemoteImagesAreCopiedAndReachTheAgent() async throws {
        try await withCTO { controller, ctoView, stub, root in
            let source = root.appendingPathComponent("photo.png")
            try writeImage(source)

            // An image waiting in the Mac composer belongs to the user in front of the Mac.
            XCTAssertTrue(ctoView.attachImage(from: source))
            _ = try await controller.performControl("mimpli_cto_send", arguments: [
                "prompt": "", "image_paths": [source.path],
            ])
            try FileManager.default.removeItem(at: source)

            XCTAssertEqual(ctoView.pendingAttachments.count, 1)
            let sentPaths = try XCTUnwrap(stub.request(at: 0)).imagePaths
            XCTAssertEqual(sentPaths.count, 1)
            XCTAssertNotEqual(sentPaths, ctoView.pendingAttachments.map(\.localPath))
            XCTAssertTrue(FileManager.default.fileExists(atPath: sentPaths[0]))

            let state = try await controller.performControl("mimpli_cto_state", arguments: [:])
            XCTAssertEqual(state["accepts_images"] as? Bool, true)
            let messages = try XCTUnwrap(state["messages"] as? [[String: Any]])
            let attachments = try XCTUnwrap(messages.first?["attachments"] as? [[String: String]])
            XCTAssertEqual(attachments.map { $0["path"] }, sentPaths)
            XCTAssertEqual(attachments.first?["filename"], "photo.png")
            XCTAssertNil(messages.last?["attachments"])

            // While CTO runs, an image without text stays recognizable in the queue.
            let second = root.appendingPathComponent("suite.png")
            try writeImage(second)
            _ = try await controller.performControl("mimpli_cto_send", arguments: [
                "prompt": "", "image_paths": [second.path],
            ])
            let queued = try await controller.performControl("mimpli_cto_state", arguments: [:])
            XCTAssertEqual(queued["queued_prompts"] as? [String], ["suite.png"])
        }
    }

    @MainActor func testInvalidRemoteImagesAreRefusedWithoutSending() async throws {
        try await withCTO { controller, _, stub, root in
            let valid = root.appendingPathComponent("ok.png")
            try writeImage(valid)
            let fake = root.appendingPathComponent("fake.png")
            try Data("texte".utf8).write(to: fake)
            let text = root.appendingPathComponent("notes.txt")
            try Data("texte".utf8).write(to: text)
            for paths in [
                [], [fake.path], [text.path], ["relative.png"], [valid.path, root.appendingPathComponent("absent.png").path],
                Array(repeating: valid.path, count: CTORemoteImages.maximumCount + 1),
            ] {
                do {
                    _ = try await controller.performControl("mimpli_cto_send", arguments: ["prompt": "", "image_paths": paths])
                    XCTFail("Accepté : \(paths)")
                } catch {}
            }
            XCTAssertEqual(stub.count, 0)
        }
    }

    @MainActor func testGoalMarkersAreStrippedBeforeStorageAndRemoteDiffusion() async throws {
        try await withCTO { controller, ctoView, stub, _ in
            _ = try await controller.performControl("mimpli_cto_send", arguments: [
                "prompt": "/goal Vérifie la livraison",
            ])
            XCTAssertEqual(stub.count, 1)

            // Live streaming partial/multiline marker is never exposed to remote iOS state
            stub.emit(index: 0, .textDelta("Validation terminée.\n\n<!--\n  GOAL_COMPLETE"))
            try await Task.sleep(for: .milliseconds(60))
            let streamingState = try await controller.performControl("mimpli_cto_state", arguments: [:])
            let streamingMessages = try XCTUnwrap(streamingState["messages"] as? [[String: Any]])
            XCTAssertEqual(streamingMessages.last?["text"] as? String, "Validation terminée.")

            // Completed message strips both GOAL_COMPLETE and GOAL_CANCELLED outside code fences before storage
            let finalMarkdown = """
            Tous les tests sont verts.
            ```html
            <!-- GOAL_COMPLETE -->
            ```
            <!--
              GOAL_COMPLETE
            -->
            """
            stub.complete(index: 0, .success(ChatableTurnResult(
                conversationID: "conv-goal-1",
                responseText: finalMarkdown,
                usage: nil
            )))
            try await Task.sleep(for: .milliseconds(60))

            let storedText = try XCTUnwrap(ctoView.transcript.messages.last?.text)
            XCTAssertTrue(storedText.contains("Tous les tests sont verts."))
            XCTAssertTrue(storedText.contains("```html\n<!-- GOAL_COMPLETE -->\n```"))
            XCTAssertEqual(storedText.components(separatedBy: "GOAL_COMPLETE").count - 1, 1)

            let finalState = try await controller.performControl("mimpli_cto_state", arguments: [:])
            XCTAssertEqual(finalState["supports_tts"] as? Bool, true)
            let remoteMessages = try XCTUnwrap(finalState["messages"] as? [[String: Any]])
            let remoteAssistantText = try XCTUnwrap(remoteMessages.last?["text"] as? String)
            XCTAssertEqual(remoteAssistantText.components(separatedBy: "GOAL_COMPLETE").count - 1, 1)

            // Notification excerpt strips internal markers and HTML tags cleanly
            let excerpt = CTONotificationContentBuilder.cleanExcerpt(
                from: "Livraison <b>prête</b>.\n<!--   GOAL_CANCELLED  -->"
            )
            XCTAssertEqual(excerpt, "Livraison prête.")
            XCTAssertEqual(CTONotificationContentBuilder.cleanExcerpt(from: "<!-- GOAL_COMPLETE -->"), "")
        }
    }

    private final class StubVoiceDaemon: CTORemoteVoiceDaemon, @unchecked Sendable {
        var capabilities: CTOVoiceCapabilities
        var isStarting = false
        var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)?
        private(set) var requests: [(text: String, engine: String, voice: String, lang: String, speed: Double)] = []

        init(capabilities: CTOVoiceCapabilities) {
            self.capabilities = capabilities
        }

        func start() -> Bool { true }
        func stop() {}

        func synthesize(
            text: String,
            engine: String,
            voice: String,
            lang: String,
            speed: Double,
            onChunk: @escaping @Sendable (Data, Double) -> Void,
            completion: @escaping @Sendable (Result<Void, Error>) -> Void
        ) {
            requests.append((text, engine, voice, lang, speed))
            var samples = [Int16](repeating: 0, count: 2400)
            for idx in samples.indices {
                samples[idx] = Int16(sin(Double(idx) * 0.12) * 6000)
            }
            let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            onChunk(pcm, 24_000)
            completion(.success(()))
        }
    }

    @MainActor func testRemoteCTOTTSEndpointUsesMacVoiceAndEncodesPlayableM4A() async throws {
        try await withCTO { controller, _, _, _ in
            // Configure the Mac's CTO voice preferences (Natural voice "claire", 1.15x)
            var prefs = controller.settings.ctoVoicePreferences
            prefs.ttsMode = .natural
            prefs.naturalVoice = "claire"
            prefs.speechSpeed = 1.15
            prefs.localeIdentifier = "fr-FR"
            controller.settings.ctoVoicePreferences = prefs

            let stubDaemon = StubVoiceDaemon(capabilities: CTOVoiceCapabilities(
                daemonConnected: true,
                kokoro: true,
                kokoroVoices: ["ff_siwis"],
                naturalVoice: true,
                naturalVoices: ["claire", "hugo"]
            ))
            let service = CTORemoteTTSService(
                makeDaemon: { stubDaemon },
                synthesizeAppleM4A: { _, _, _ in
                    XCTFail("Apple fallback must not run when Mac natural voice is available")
                    return (Data(), "Thomas")
                }
            )
            controller.ctoRemoteTTSSynthesizer = { text, voicePrefs in
                try await service.synthesize(text: text, preferences: voicePrefs)
            }

            // 1. Marker-only input produces empty payload without invoking TTS
            let markerOnly = try await controller.performControl("mimpli_cto_tts", arguments: [
                "text": "<!--\n  GOAL_COMPLETE \n-->",
            ])
            XCTAssertEqual(markerOnly["empty"] as? Bool, true)
            XCTAssertEqual(markerOnly["data"] as? String, "")
            XCTAssertEqual(stubDaemon.requests.count, 0)

            // 2. Markdown reply strips GOAL_CANCELLED & code blocks, synthesizes with Mac's natural voice, and encodes valid M4A
            let response = try await controller.performControl("mimpli_cto_tts", arguments: [
                "text": "**Build** validé sur `dev`.\n```bash\nswift test\n```\n<!-- GOAL_CANCELLED -->",
            ])
            XCTAssertEqual(response["format"] as? String, "m4a")
            XCTAssertEqual(response["mime_type"] as? String, "audio/mp4")
            XCTAssertEqual(response["engine"] as? String, "natural")
            XCTAssertEqual(response["voice"] as? String, "claire")
            XCTAssertEqual(response["empty"] as? Bool, false)
            XCTAssertEqual(try XCTUnwrap(response["playback_rate"] as? Double), 1.15, accuracy: 0.001)

            XCTAssertEqual(stubDaemon.requests.count, 1)
            XCTAssertEqual(stubDaemon.requests[0].text, "Build validé sur dev.")
            XCTAssertEqual(stubDaemon.requests[0].engine, "natural")
            XCTAssertEqual(stubDaemon.requests[0].voice, "claire")
            XCTAssertEqual(stubDaemon.requests[0].lang, "fr-fr")

            let b64 = try XCTUnwrap(response["data"] as? String)
            let m4aData = try XCTUnwrap(Data(base64Encoded: b64))
            XCTAssertGreaterThan(m4aData.count, 100)
            let player = try AVAudioPlayer(data: m4aData, fileTypeHint: AVFileType.m4a.rawValue)
            XCTAssertGreaterThan(player.duration, 0.05)

            // 3. Kokoro fallback when naturalVoice is unavailable on the Mac
            let kokoroDaemon = StubVoiceDaemon(capabilities: CTOVoiceCapabilities(
                daemonConnected: true,
                kokoro: true,
                kokoroVoices: ["ff_siwis"],
                naturalVoice: false
            ))
            let kokoroService = CTORemoteTTSService(makeDaemon: { kokoroDaemon })
            let kokoroAudio = try await kokoroService.synthesize(text: "Bonjour depuis le Mac.", preferences: prefs)
            XCTAssertEqual(kokoroAudio.engine, "kokoro")
            XCTAssertEqual(kokoroAudio.voice, "ff_siwis")
            XCTAssertEqual(kokoroAudio.playbackRate, 1.0, accuracy: 0.001)
            XCTAssertFalse(kokoroAudio.isEmpty)
        }
    }
}

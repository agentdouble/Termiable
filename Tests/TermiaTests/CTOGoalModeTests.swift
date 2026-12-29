import AppKit
import XCTest
@testable import Termia
@testable import ChatableModule

private final class GoalTestTurnHandle: ChatableTurnHandle, @unchecked Sendable {
    func cancel() {}
}

private final class GoalTestAgentClient: ChatableAgentRunning, @unchecked Sendable {
    struct Entry {
        let request: ChatableTurnRequest
        let onUpdate: @Sendable (ChatableStreamUpdate) -> Void
        let onComplete: @Sendable (ChatableTurnOutcome) -> Void
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    var turns: [Entry] {
        lock.withLock { entries }
    }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        lock.withLock {
            entries.append(Entry(request: request, onUpdate: onUpdate, onComplete: onComplete))
        }
        return GoalTestTurnHandle()
    }
}

final class CTOGoalModeTests: XCTestCase {
    private func settle(_ duration: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-goal-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }

    // MARK: - 1. /goal Parsing & Formatting

    func testGoalCommandParsingAndFormatting() {
        XCTAssertEqual(
            CTOGoalCommand.parse("/goal Implémente le mode sombre avec tests verts"),
            CTOGoalCommand(isGoal: true, body: "Implémente le mode sombre avec tests verts")
        )
        XCTAssertEqual(
            CTOGoalCommand.parse("  /GOAL\nRefais le header\nCritères : 0 warning  "),
            CTOGoalCommand(isGoal: true, body: "Refais le header\nCritères : 0 warning")
        )
        XCTAssertEqual(
            CTOGoalCommand.parse("/goal"),
            CTOGoalCommand(isGoal: true, body: "")
        )
        XCTAssertEqual(
            CTOGoalCommand.parse("/goal   "),
            CTOGoalCommand(isGoal: true, body: "")
        )

        // Must NOT trigger on words merely sharing the prefix or mid-sentence occurrences
        XCTAssertEqual(
            CTOGoalCommand.parse("/goals liste"),
            CTOGoalCommand(isGoal: false, body: "/goals liste")
        )
        XCTAssertEqual(
            CTOGoalCommand.parse("Bonjour /goal test"),
            CTOGoalCommand(isGoal: false, body: "Bonjour /goal test")
        )
        XCTAssertEqual(
            CTOGoalCommand.parse("/plan Étapes"),
            CTOGoalCommand(isGoal: false, body: "/plan Étapes")
        )
        XCTAssertEqual(
            CTOGoalCommand.parse("/compact"),
            CTOGoalCommand(isGoal: false, body: "/compact")
        )

        // Prefixing helper never double-prefixes
        XCTAssertEqual(CTOGoalCommand.prefixedPrompt("Corrige les tests"), "/goal Corrige les tests")
        XCTAssertEqual(CTOGoalCommand.prefixedPrompt("/goal Corrige les tests"), "/goal Corrige les tests")
        XCTAssertEqual(CTOGoalCommand.prefixedPrompt("  /GOAL  Corrige  "), "/goal Corrige")
        XCTAssertEqual(CTOGoalCommand.prefixedPrompt("   "), "")
    }

    // MARK: - 2. Autocomplete & Slash Catalog

    @MainActor func testSlashCatalogIncludesGoalForCTOAndComposerAutocompleteSelectsIt() throws {
        _ = NSApplication.shared
        let ctoCommands = ChatableSlashCatalog.builtInCommands(for: .cto)
        let directCommands = ChatableSlashCatalog.builtInCommands(for: .direct)

        XCTAssertEqual(ctoCommands.first?.command, "/goal")
        XCTAssertEqual(ctoCommands.first?.action, .goal)
        XCTAssertEqual(ctoCommands.first?.symbol, "target")
        XCTAssertFalse(directCommands.contains { $0.command == "/goal" })

        XCTAssertEqual(ChatableSlashCatalog.filter(ctoCommands, query: "go").first?.command, "/goal")
        XCTAssertEqual(ChatableSlashCatalog.filter(ctoCommands, query: "goal").first?.command, "/goal")
        XCTAssertEqual(ChatableSlashCatalog.filter(ctoCommands, query: "comp").first?.command, "/compact")
        XCTAssertEqual(ChatableSlashCatalog.filter(ctoCommands, query: "plan").first?.command, "/plan")

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let client = GoalTestAgentClient()
        let tab = ChatableTabState(directory: root.path, agent: .claude, mode: .cto)
        let view = ChatableView(
            state: tab,
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("t.json")),
            agentClient: client
        )
        view.setSlashCommandsForTesting(ctoCommands)

        view.inputView.string = "/go"
        view.inputView.setSelectedRange(NSRange(location: 3, length: 0))
        view.refreshAutocomplete()

        XCTAssertFalse(view.inlineMenu.isHidden)
        XCTAssertEqual(view.inlineMenu.highlightedItem?.title, "/goal")

        if let item = view.inlineMenu.highlightedItem {
            view.applyAutocompleteItem(item)
        }
        XCTAssertEqual(view.inputView.string, "/goal ")
        XCTAssertTrue(view.inlineMenu.isHidden)
        XCTAssertEqual(client.turns.count, 0, "Selecting /goal from autocomplete prepares the prompt instead of sending empty")
    }

    // MARK: - 3. Prompt Directive Injection & User Bubble Badge

    @MainActor func testCTOSubmitWithGoalInjectsDirectiveAcrossTurnsAndRendersUserBubbleBadge() throws {
        _ = NSApplication.shared
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)

        let client = GoalTestAgentClient()
        let tab = ChatableTabState(directory: root.path, agent: .claude, mode: .cto)
        let view = ChatableView(
            state: tab,
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("t.json")),
            agentClient: client
        )
        view.ctoCompletionDebounceInterval = 0.02

        // Turn 0: initial /goal turn (with full system instructions)
        view.submit(prompt: "/goal Ajoute l’export CSV avec tests unitaires verts")
        XCTAssertEqual(client.turns.count, 1)
        let turn0Prompt = client.turns[0].request.prompt
        XCTAssertTrue(turn0Prompt.contains("[Mode Goal actif]"))
        XCTAssertTrue(turn0Prompt.contains("critères de validation"))
        XCTAssertTrue(turn0Prompt.contains("cto_worker_send"))
        XCTAssertTrue(turn0Prompt.hasSuffix("[Message utilisateur]\nAjoute l’export CSV avec tests unitaires verts"))
        XCTAssertEqual(view.transcript.messages.first?.text, "/goal Ajoute l’export CSV avec tests unitaires verts")

        // User bubble renders the compact /goal badge cleanly, while regular messages do not
        let goalRow = ChatableMessageRowView(message: try XCTUnwrap(view.transcript.messages.first))
        goalRow.frame = NSRect(x: 0, y: 0, width: 640, height: 120)
        goalRow.layoutSubtreeIfNeeded()
        let goalBadges = descendants(of: goalRow).filter { $0.accessibilityIdentifier() == "chatable.userBubble.goalBadge" }
        XCTAssertEqual(goalBadges.count, 1)
        XCTAssertLessThan(try XCTUnwrap(goalBadges.first).frame.width, 90, "/goal badge must stay compact instead of stretching")
        let normalRow = ChatableMessageRowView(message: ChatableMessage(role: .user, text: "/plan Étapes"))
        let normalBadges = descendants(of: normalRow).filter { $0.accessibilityIdentifier() == "chatable.userBubble.goalBadge" }
        XCTAssertTrue(normalBadges.isEmpty)

        // Spawn a worker during the Goal turn and finish CTO turn 0
        _ = try view.ctoSpawnWorker(CTOWorkerSpawnOptions(name: "app · export", path: "app", prompt: "Implémente CSV", agent: .claude))
        XCTAssertEqual(client.turns.count, 2) // index 1 = worker
        client.turns[0].onComplete(.success(ChatableTurnResult(conversationID: "cto-conv-goal", responseText: "Worker lancé en mode Goal.")))
        settle(0.08)

        // Worker finishes -> CTO completion wakeup carries Goal verification reminder
        client.turns[1].onComplete(.success(ChatableTurnResult(conversationID: "w-1", responseText: "Export CSV prêt.")))
        settle(0.12)
        XCTAssertEqual(client.turns.count, 3)
        XCTAssertTrue(client.turns[2].request.prompt.contains("[Mode Goal actif]"))
        XCTAssertTrue(client.turns[2].request.prompt.contains("critère de validation"))
        client.turns[2].onComplete(.success(ChatableTurnResult(conversationID: "cto-conv-goal", responseText: "Tous les critères sont validés.")))
        settle(0.08)

        // Follow-up normal turn: must NOT carry [Mode Goal actif]
        view.submit(prompt: "Fais un point rapide")
        XCTAssertEqual(client.turns.count, 4)
        XCTAssertFalse(client.turns[3].request.prompt.contains("[Mode Goal actif]"))
        client.turns[3].onComplete(.success(ChatableTurnResult(conversationID: "cto-conv-goal", responseText: "Tout est vert.")))
        settle(0.08)

        // Follow-up /goal turn (without full system instructions): MUST inject [Mode Goal actif]
        view.submit(prompt: "/goal Corrige les avertissements de compilation")
        XCTAssertEqual(client.turns.count, 5)
        XCTAssertTrue(client.turns[4].request.prompt.contains("[Mode Goal actif]"))
        XCTAssertTrue(client.turns[4].request.prompt.hasSuffix("[Message utilisateur]\nCorrige les avertissements de compilation"))
        client.turns[4].onComplete(.success(ChatableTurnResult(conversationID: "cto-conv-goal", responseText: "OK.")))
        settle(0.08)

        // Existing /plan command still expands normally without Goal directive
        view.submit(prompt: "/plan Refonte réglages")
        XCTAssertEqual(client.turns.count, 6)
        XCTAssertFalse(client.turns[5].request.prompt.contains("[Mode Goal actif]"))
        XCTAssertTrue(client.turns[5].request.prompt.contains("Propose un plan détaillé étape par étape avant d’implémenter : Refonte réglages"))
    }

    // MARK: - 4. Goal Shortcut Persistence, Conflict Detection & Key Capture

    func testGoalShortcutPersistenceConflictDetectionAndCaptureSession() throws {
        let suite = "Termia.CTOGoalShortcut.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let optionG = CTOVoiceKeyBinding(
            keyCode: 5,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
            displayLabel: "⌥ G"
        )
        let cmdJ = CTOVoiceKeyBinding(
            keyCode: 38,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.command.rawValue,
            displayLabel: "⌘ J"
        )

        // Defaults: standard = Right Option, goal = nil
        var prefs = CTOVoicePreferences.load(from: defaults)
        XCTAssertEqual(prefs.pushToTalkKey, .rightOption)
        XCTAssertNil(prefs.goalPushToTalkKey)

        // Conflict detection on CTOVoicePreferences (both directions)
        XCTAssertEqual(prefs.shortcutConflict(for: .rightOption, kind: .goal), "Dictée CTO")
        XCTAssertNil(prefs.shortcutConflict(for: optionG, kind: .goal))

        prefs.goalPushToTalkKey = optionG
        prefs.save(to: defaults)

        let reloaded = CTOVoicePreferences.load(from: defaults)
        XCTAssertEqual(reloaded.goalPushToTalkKey, optionG)
        XCTAssertEqual(reloaded.shortcutConflict(for: optionG, kind: .standard), "Dictée CTO · Mode Goal")
        XCTAssertNil(reloaded.shortcutConflict(for: .fnKey, kind: .standard))

        // TermiaSettings integration: persistence, voice-vs-voice & voice-vs-app conflict, reset
        let settings = TermiaSettings(defaults: defaults)
        XCTAssertEqual(settings.voiceShortcut(for: .goal), optionG)
        XCTAssertEqual(settings.voiceShortcutConflict(for: .rightOption, kind: .goal), "Dictée CTO")
        XCTAssertEqual(settings.voiceShortcutConflict(for: cmdJ, kind: .goal), "Parler à CTO")
        XCTAssertNil(settings.voiceShortcutConflict(for: .rightCommand, kind: .goal))

        settings.setVoiceShortcut(.rightCommand, for: .goal)
        XCTAssertEqual(TermiaSettings(defaults: defaults).voiceShortcut(for: .goal), .rightCommand)

        settings.resetShortcuts()
        XCTAssertEqual(settings.voiceShortcut(for: .standard), .rightOption)
        XCTAssertNil(settings.voiceShortcut(for: .goal))

        // Pure key capture state machine:
        // (a) Single modifier press & release captures modifier-only binding
        var capture = CTOVoiceKeyCaptureSession()
        XCTAssertEqual(capture.processFlagsChanged(keyCode: 61, flags: [.option]), .none)
        XCTAssertEqual(capture.processFlagsChanged(keyCode: 61, flags: []), .captured(.rightOption))

        // (b) Modifier press followed by regular key captures combination (not the modifier alone!)
        XCTAssertEqual(capture.processFlagsChanged(keyCode: 58, flags: [.option]), .none)
        let optGEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 1,
            windowNumber: 0, context: nil, characters: "g", charactersIgnoringModifiers: "g",
            isARepeat: false, keyCode: 5
        ))
        XCTAssertEqual(capture.process(optGEvent), .captured(optionG))
        XCTAssertEqual(capture.processFlagsChanged(keyCode: 58, flags: []), .none)

        // (c) Multi-modifier combination does not capture on release if cancelled by Escape
        XCTAssertEqual(capture.processFlagsChanged(keyCode: 59, flags: [.control]), .none)
        XCTAssertEqual(capture.processFlagsChanged(keyCode: 56, flags: [.control, .shift]), .none)
        let escEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 2,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        XCTAssertEqual(capture.process(escEvent), .cancelled)
    }

    @MainActor func testSettingsViewsExposeGoalVoiceShortcutControls() throws {
        _ = NSApplication.shared
        let suite = "Termia.GoalSettingsUI.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let optionG = CTOVoiceKeyBinding(
            keyCode: 5,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
            displayLabel: "⌥ G"
        )
        let settings = TermiaSettings(defaults: defaults)
        settings.setVoiceShortcut(optionG, for: .goal)

        // 1. Main macOS Settings -> Raccourcis
        let controller = SettingsController(settings: settings)
        controller.view.setFrameSize(NSSize(width: 720, height: 600))
        controller.select(.shortcuts)
        controller.view.layoutSubtreeIfNeeded()

        let allViews = descendants(of: controller.view)
        let standardBtn = try XCTUnwrap(allViews.first { $0.accessibilityIdentifier() == "settings.voiceShortcut.standard" } as? WorkspaceButton)
        let goalBtn = try XCTUnwrap(allViews.first { $0.accessibilityIdentifier() == "settings.voiceShortcut.goal" } as? WorkspaceButton)
        let clearBtn = try XCTUnwrap(allViews.first { $0.accessibilityIdentifier() == "settings.voiceShortcut.goal.clear" } as? WorkspaceButton)
        XCTAssertEqual(standardBtn.title, CTOVoiceKeyBinding.rightOption.displayLabel)
        XCTAssertEqual(goalBtn.title, "⌥ G")
        XCTAssertFalse(clearBtn.isHidden)

        clearBtn.performClick(nil)
        XCTAssertNil(settings.voiceShortcut(for: .goal))
        XCTAssertEqual(goalBtn.title, "Non défini")
        XCTAssertTrue(clearBtn.isHidden)

        // 2. CTO Voice Settings popover
        let voicePrefs = CTOVoicePreferences(pushToTalkKey: .rightOption, goalPushToTalkKey: optionG)
        let voiceSettings = CTOVoiceSettingsController(preferences: voicePrefs, capabilities: CTOVoiceCapabilities())
        var received: CTOVoicePreferences?
        voiceSettings.onPreferencesChanged = { received = $0 }
        voiceSettings.view.layoutSubtreeIfNeeded()

        let popoverViews = descendants(of: voiceSettings.view)
        let popoverGoalBtn = try XCTUnwrap(popoverViews.first { $0.accessibilityIdentifier() == "chatable.voice.goalKeyBind" } as? WorkspaceButton)
        let popoverClearBtn = try XCTUnwrap(popoverViews.first { $0.accessibilityIdentifier() == "chatable.voice.goalKeyClear" } as? WorkspaceButton)
        XCTAssertEqual(popoverGoalBtn.title, "⌥ G")
        XCTAssertFalse(popoverClearBtn.isHidden)

        let stack = try XCTUnwrap(voiceSettings.view.subviews.first as? NSStackView)
        XCTAssertLessThanOrEqual(stack.fittingSize.height + 24, CTOVoiceSettingsController.preferredSize.height)

        popoverClearBtn.performClick(nil)
        XCTAssertNil(received?.goalPushToTalkKey)
        XCTAssertEqual(popoverGoalBtn.title, "Non défini")
    }

    // MARK: - 5. Goal Dictation Routing -> Overlay Badge -> Automatic /goal Submission

    @MainActor func testGoalDictationRoutesToSlashGoalPromptAndShowsOverlayAndBarBadges() throws {
        _ = NSApplication.shared
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let optionG = CTOVoiceKeyBinding(
            keyCode: 5,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
            displayLabel: "⌥ G"
        )

        // Part A: Immediate review mode via synthetic Option + G key combo (even when Right Option is standard PTT!)
        let immediatePrefs = CTOVoicePreferences(
            triggerMode: .pushToTalk,
            pushToTalkKey: .rightOption,
            goalPushToTalkKey: optionG,
            reviewMode: .immediate
        )
        let tab = FakeVoiceTab(immediatePrefs, floor: floor, router: router)
        defer { tab.engine.stop() }
        tab.visibility = .visible
        router.refresh()

        var observedIntents: [CTOVoiceDictationIntent] = []
        tab.engine.onDictationIntentChanged = { observedIntents.append($0) }

        let now = ProcessInfo.processInfo.systemUptime
        // User presses Right Option first, then G -> must switch cleanly to Goal intent!
        let optDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: [.option], timestamp: now,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 61
        ))
        let optGDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: now + 0.03,
            windowNumber: 0, context: nil, characters: "g", charactersIgnoringModifiers: "g",
            isARepeat: false, keyCode: 5
        ))
        let optGUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [.option], timestamp: now + 0.50,
            windowNumber: 0, context: nil, characters: "g", charactersIgnoringModifiers: "g",
            isARepeat: false, keyCode: 5
        ))
        tab.engine.handlePushToTalkKeyEvent(optDown)
        tab.engine.handlePushToTalkKeyEvent(optGDown)
        settle(0.03)
        XCTAssertEqual(tab.engine.activeDictationIntent, .goal)
        XCTAssertTrue(observedIntents.contains(.goal))

        tab.engine.handlePushToTalkKeyEvent(optGUp)
        settle(0.35)
        XCTAssertEqual(tab.transcriptions.count, 1)
        tab.transcriptions[0]("Optimise le temps de démarrage avec mesures")
        settle(0.03)
        XCTAssertEqual(tab.sent, ["/goal Optimise le temps de démarrage avec mesures"])
        XCTAssertEqual(tab.engine.activeDictationIntent, .standard)

        // Standard dictation right after stays unprefixed
        tab.engine.pressPushToTalk(at: now + 1.0, intent: .standard)
        tab.engine.releasePushToTalk(at: now + 1.5)
        settle(0.35)
        XCTAssertEqual(tab.transcriptions.count, 2)
        tab.transcriptions[1]("Montre le statut Git")
        settle(0.03)
        XCTAssertEqual(tab.sent, [
            "/goal Optimise le temps de démarrage avec mesures",
            "Montre le statut Git",
        ])

        // Part B: Floating overlay & composer voice bar show clear "Goal" badge and route draft confirmation to /goal
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        var overlaySent: [String] = []
        overlay.onSendDraft = { overlaySent.append($0) }

        overlay.updateDictationIntent(.goal)
        overlay.update(phase: .userSpeaking, isMuted: false)
        overlay.show()
        XCTAssertTrue(overlay.showsGoalBadge)
        XCTAssertGreaterThan(overlay.panel.frame.width, 36, "Goal badge expands the recording pill immediately")

        // Post-transcription idle before draft review (matches CTOVoiceEngine.deliver sequence)
        overlay.updateDictationIntent(.standard)
        overlay.update(phase: .readyToHold("⌥"), isMuted: false)
        XCTAssertFalse(overlay.showsGoalBadge)

        overlay.presentEditableDraft("Ajoute le mode hors ligne", mode: .manual, intent: .goal)
        XCTAssertTrue(overlay.showsGoalBadge)
        XCTAssertEqual(overlay.textArea.text, "Ajoute le mode hors ligne")
        overlay.confirmCurrentDraft()
        XCTAssertEqual(overlaySent, ["/goal Ajoute le mode hors ligne"])
        XCTAssertFalse(overlay.showsGoalBadge)

        let bar = CTOVoiceBarView()
        bar.updateIntent(.goal)
        bar.update(phase: .userSpeaking, isMuted: false)
        XCTAssertFalse(bar.goalBadge.isHidden)
        bar.updateIntent(.standard)
        XCTAssertTrue(bar.goalBadge.isHidden)

        // Part C: End-to-end CTO ChatableView receives Goal prompt directive when overlay sends Goal draft
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let client = GoalTestAgentClient()
        let chatView = ChatableView(
            state: ChatableTabState(directory: root.path, agent: .claude, mode: .cto),
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("t.json")),
            agentClient: client
        )
        overlay.onSendDraft = { chatView.submit(prompt: $0) }
        overlay.presentEditableDraft("Refais les migrations SQL avec rollback", mode: .manual, intent: .goal)
        overlay.confirmCurrentDraft()

        XCTAssertEqual(client.turns.count, 1)
        XCTAssertTrue(client.turns[0].request.prompt.contains("[Mode Goal actif]"))
        XCTAssertEqual(chatView.transcript.messages.first?.text, "/goal Refais les migrations SQL avec rollback")
    }

    // MARK: - 6. Visual Previews (Day & Night) when CTO_SNAPSHOT_DIR is set

    @MainActor func testRenderGoalModePreviews() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"] else {
            throw XCTSkip("CTO_SNAPSHOT_DIR absent.")
        }
        _ = NSApplication.shared
        defer { NSApplication.shared.appearance = nil }

        let optionG = CTOVoiceKeyBinding(
            keyCode: 5,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
            displayLabel: "⌥ G"
        )

        for (name, appearance) in [("clair", NSAppearance.Name.aqua), ("sombre", .darkAqua)] {
            NSApplication.shared.appearance = NSAppearance(named: appearance)

            func write(_ view: NSView, _ filename: String, size: NSSize) throws {
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: size),
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = view
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                settle(0.25)
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("\(filename)-\(name).png")
                )
                window.contentView = nil
            }

            // 1. Main macOS Settings -> Raccourcis (showing Dictée CTO & Dictée CTO · Mode Goal)
            let suite = "Termia.GoalPreview.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = TermiaSettings(defaults: defaults)
            settings.setVoiceShortcut(optionG, for: .goal)
            let settingsController = SettingsController(settings: settings)
            settingsController.select(.shortcuts)
            try write(settingsController.view, "reglages-raccourci-goal", size: NSSize(width: 760, height: 520))

            // 2. CTO Voice Settings popover (showing Touche PTT + Touche Goal)
            let voicePrefs = CTOVoicePreferences(pushToTalkKey: .rightOption, goalPushToTalkKey: optionG)
            let voiceSettings = CTOVoiceSettingsController(preferences: voicePrefs, capabilities: CTOVoiceCapabilities())
            try write(voiceSettings.view, "reglages-vocal-goal", size: CTOVoiceSettingsController.preferredSize)

            // 3. CTO Chat with /goal bubble, active Goal voice bar, and /go autocomplete menu highlighting /goal
            let root = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: root) }
            let client = GoalTestAgentClient()
            let chatView = ChatableView(
                state: ChatableTabState(directory: root.path, agent: .claude, mode: .cto),
                connection: nil,
                transcriptStore: ChatableTranscriptStore(url: root.appendingPathComponent("t.json")),
                agentClient: client
            )
            chatView.setSlashCommandsForTesting(ChatableSlashCatalog.builtInCommands(for: .cto))
            chatView.submit(prompt: "/goal Refais le système de cache avec tests de non-régression et preuves complètes")
            client.turns[0].onComplete(.success(ChatableTurnResult(
                conversationID: "c-goal",
                responseText: "Critères définis : compilation sans avertissement, suite de tests verte et mesure avant/après. Je lance un worker approfondi."
            )))
            settle(0.1)
            chatView.updateVoiceButtonAppearance(forceActiveForPreview: true)
            chatView.ctoVoiceBar.updateIntent(.goal)
            chatView.ctoVoiceBar.update(phase: .userSpeaking, isMuted: false)
            chatView.ctoVoiceBar.updateTranscript("Ajoute aussi la validation des conflits de raccourcis")
            chatView.ctoVoiceBar.updateLevel(0.76)
            chatView.ctoVoiceBar.isHidden = false
            chatView.inputView.string = "/"
            chatView.inputView.setSelectedRange(NSRange(location: 1, length: 0))
            chatView.refreshAutocomplete()
            try write(chatView, "menu-goal-chat", size: NSSize(width: 960, height: 640))

            // 4. Floating Goal recording overlay pill
            let overlay = CTOVoiceOverlayController()
            defer { overlay.hide() }
            overlay.updateDictationIntent(.goal)
            overlay.update(phase: .userSpeaking, isMuted: false)
            overlay.updateLiveTranscript("Implémente le mode Goal avec raccourci global et tests complets")
            overlay.updateLevel(0.75)
            overlay.refreshThemeColors()
            let pillCanvas = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 92))
            WorkspaceTheme.fill(pillCanvas, color: WorkspaceTheme.canvas)
            if let overlayContent = overlay.panel.contentView {
                overlayContent.removeFromSuperview()
                overlayContent.frame = NSRect(
                    x: (460 - overlay.panel.frame.width) / 2,
                    y: (92 - overlay.panel.frame.height) / 2,
                    width: overlay.panel.frame.width,
                    height: overlay.panel.frame.height
                )
                pillCanvas.addSubview(overlayContent)
            }
            try write(pillCanvas, "overlay-goal", size: NSSize(width: 460, height: 92))
        }
    }
}

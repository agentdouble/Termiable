import AppKit
import AppUI
import XCTest
@testable import ChatableModule

final class CTOVoiceCancelTests: XCTestCase {
    private func settle(_ duration: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    private func makeKeyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = "",
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isRepeat: Bool = false
    ) throws -> NSEvent {
        if type == .flagsChanged {
            return try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: timestamp,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: keyCode
            ))
        }
        return try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: timestamp,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isRepeat,
            keyCode: keyCode
        ))
    }

    // MARK: - 1. Escape during Push-to-Talk hold (standard & Goal)

    @MainActor func testEscapeDuringHoldStandardAndGoalCancelsImmediatelyAndIgnoresRelease() throws {
        _ = NSApplication.shared
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let optionG = CTOVoiceKeyBinding(
            keyCode: 5,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
            displayLabel: "⌥ G"
        )
        let prefs = CTOVoicePreferences(
            pushToTalkKey: .rightOption,
            goalPushToTalkKey: optionG,
            reviewMode: .autoGrace
        )
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .focused
        let overlay = CTOVoiceOverlayController()
        defer { tab.engine.stop(); overlay.hide() }

        var drafts: [(String, CTOVoiceDictationIntent)] = []
        var cancelCount = 0
        tab.engine.onIntentDraftReadyForReview = { text, mode, intent in
            drafts.append((text, intent))
            overlay.presentEditableDraft(text, mode: mode, intent: intent)
        }
        tab.engine.onDictationCancelled = {
            cancelCount += 1
            overlay.cancelCurrentDraft()
            overlay.hide()
        }

        // Standard Push-to-Talk (Right Option)
        var t = ProcessInfo.processInfo.systemUptime
        overlay.show()
        XCTAssertTrue(overlay.panel.isVisible)
        let pressStandard = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [.option], timestamp: t)
        tab.engine.handlePushToTalkKeyEvent(pressStandard)
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .userSpeaking)

        // Press Escape while holding
        t += 0.35
        let esc = try makeKeyEvent(type: .keyDown, keyCode: 53, modifiers: [.option], characters: "\u{1B}", timestamp: t)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(esc))
        settle(0.05)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertFalse(overlay.panel.isVisible, "Escape must close the voice pill immediately")
        XCTAssertNotEqual(tab.engine.phase, .userSpeaking)

        // Releasing Right Option afterwards must not start transcription or send anything
        t += 0.2
        let releaseStandard = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [], timestamp: t)
        tab.engine.handlePushToTalkKeyEvent(releaseStandard)
        settle(0.35)
        XCTAssertTrue(tab.transcriptions.isEmpty)
        XCTAssertTrue(tab.sent.isEmpty)
        XCTAssertTrue(drafts.isEmpty)

        // Goal Push-to-Talk (⌥ G)
        t += 0.5
        overlay.show()
        let pressGoal = try makeKeyEvent(type: .keyDown, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(pressGoal))
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .userSpeaking)
        XCTAssertEqual(tab.engine.activeDictationIntent, .goal)

        // Press Escape while holding ⌥ G
        t += 0.35
        let escGoal = try makeKeyEvent(type: .keyDown, keyCode: 53, modifiers: [.option], characters: "\u{1B}", timestamp: t)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(escGoal))
        settle(0.05)
        XCTAssertEqual(cancelCount, 2)
        XCTAssertFalse(overlay.panel.isVisible)
        XCTAssertEqual(tab.engine.activeDictationIntent, .standard)

        // Releasing G afterwards must not send anything
        t += 0.2
        let releaseGoal = try makeKeyEvent(type: .keyUp, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t)
        _ = tab.engine.handlePushToTalkKeyEvent(releaseGoal)
        settle(0.35)
        XCTAssertTrue(tab.transcriptions.isEmpty)
        XCTAssertTrue(tab.sent.isEmpty)
        XCTAssertTrue(drafts.isEmpty)
    }

    // MARK: - 2. Escape during active transcription

    @MainActor func testEscapeDuringTranscriptionDropsLateResultAndClosesPill() throws {
        _ = NSApplication.shared
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(pushToTalkKey: .rightOption, reviewMode: .autoGrace)
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .focused
        let overlay = CTOVoiceOverlayController()
        defer { tab.engine.stop(); overlay.hide() }

        var drafts: [String] = []
        var cancelled = false
        tab.engine.onIntentDraftReadyForReview = { text, mode, intent in
            drafts.append(text)
            overlay.presentEditableDraft(text, mode: mode, intent: intent)
        }
        tab.engine.onDictationCancelled = {
            cancelled = true
            overlay.cancelCurrentDraft()
            overlay.hide()
        }

        overlay.show()
        var t = ProcessInfo.processInfo.systemUptime
        tab.engine.pressPushToTalk(at: t)
        t += 0.4
        tab.engine.releasePushToTalk(at: t)
        // Wait for the 0.25s release tail to kick off transcription
        settle(0.35)
        XCTAssertEqual(tab.transcriptions.count, 1)
        XCTAssertEqual(tab.engine.phase, .transcribing)

        // Press Escape while transcription is still running
        let esc = try makeKeyEvent(type: .keyDown, keyCode: 53, characters: "\u{1B}", timestamp: t + 0.4)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(esc))
        settle(0.05)
        XCTAssertTrue(cancelled)
        XCTAssertFalse(overlay.panel.isVisible)
        XCTAssertNotEqual(tab.engine.phase, .transcribing)

        // Late transcription result must be completely ignored
        tab.transcriptions[0]("Message qui ne doit pas partir")
        settle(0.1)
        XCTAssertTrue(drafts.isEmpty)
        XCTAssertTrue(tab.sent.isEmpty)
        XCTAssertFalse(overlay.hasPendingDraft)
        XCTAssertFalse(overlay.panel.isVisible)
    }

    // MARK: - 3. Grace countdown cancellation (Annuler button & Escape)

    @MainActor func testGraceCountdownCancelByButtonAndByEscape() throws {
        _ = NSApplication.shared
        XCTAssertEqual(CTOVoiceOverlayController.defaultGraceDuration, 1.2, accuracy: 0.001)
        XCTAssertEqual(CTOVoicePreferences().reviewMode, .autoGrace)

        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let tab = FakeVoiceTab(CTOVoicePreferences(reviewMode: .autoGrace), floor: floor, router: router)
        tab.visibility = .focused
        let overlay = CTOVoiceOverlayController()
        defer { tab.engine.stop(); overlay.hide() }

        var sent: [String] = []
        var cancelEvents = 0
        overlay.onSendDraft = { sent.append($0) }
        overlay.onCancelDraft = {
            cancelEvents += 1
            overlay.hide()
        }
        overlay.onPendingDraftChanged = { tab.engine.hasDraftInReview = $0 }
        overlay.onCountdownChanged = { tab.engine.isDraftAboutToBeSent = $0 }
        tab.engine.onDictationCancelled = {
            overlay.cancelCurrentDraft()
            overlay.hide()
        }

        // Cancel by clicking the "Annuler" button during the grace countdown
        overlay.presentEditableDraft("Supprime la base de production", mode: .autoGrace, graceDuration: 0.4)
        XCTAssertTrue(overlay.hasPendingDraft)
        XCTAssertTrue(overlay.panel.isVisible)
        XCTAssertFalse(overlay.cancelDraftButton.isHidden)
        XCTAssertEqual(overlay.cancelDraftButton.title, "Annuler")
        XCTAssertGreaterThan(overlay.cancelDraftButton.frame.width, 50)

        overlay.cancelDraftButton.performClick(nil)
        settle(0.5)
        XCTAssertEqual(cancelEvents, 1)
        XCTAssertFalse(overlay.hasPendingDraft)
        XCTAssertFalse(overlay.panel.isVisible)
        XCTAssertTrue(sent.isEmpty)

        // Cancel by pressing Escape during the grace countdown (even when panel is non-activating / not key)
        overlay.presentEditableDraft("Autre commande à annuler", mode: .autoGrace, graceDuration: 0.4)
        XCTAssertTrue(overlay.hasPendingDraft)
        XCTAssertTrue(tab.engine.hasDraftInReview)
        let esc = try makeKeyEvent(type: .keyDown, keyCode: 53, characters: "\u{1B}")
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(esc))
        settle(0.5)
        XCTAssertEqual(cancelEvents, 2)
        XCTAssertFalse(overlay.hasPendingDraft)
        XCTAssertFalse(overlay.panel.isVisible)
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: - 4. Automatic send at the end of the ~1.2 s grace delay

    @MainActor func testGraceCountdownAutoSendsAfterDelayWithoutExtraClick() {
        _ = NSApplication.shared
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }

        var sent: [String] = []
        overlay.onSendDraft = { sent.append($0) }

        overlay.presentEditableDraft("Lance les tests unitaires", mode: .autoGrace)
        XCTAssertTrue(overlay.hasPendingDraft)
        XCTAssertFalse(overlay.cancelDraftButton.isHidden)

        // Still waiting well before 1.2 s
        settle(0.45)
        XCTAssertTrue(sent.isEmpty, "Message must not be sent immediately before the grace delay expires")
        XCTAssertTrue(overlay.hasPendingDraft)

        // Sent automatically once ~1.2 s has elapsed
        settle(1.0)
        XCTAssertEqual(sent, ["Lance les tests unitaires"])
        XCTAssertFalse(overlay.hasPendingDraft)

        // Goal intent also auto-sends with /goal prefix
        overlay.presentEditableDraft("Corrige le build", mode: .autoGrace, graceDuration: 0.25, intent: .goal)
        settle(0.4)
        XCTAssertEqual(sent, ["Lance les tests unitaires", "/goal Corrige le build"])
    }

    // MARK: - 5. Filtering <!-- GOAL_COMPLETE --> / <!-- GOAL_CANCELLED -->

    @MainActor func testGoalInternalHTMLCommentsFilteredInRenderingOverlayAndTTS() {
        _ = NSApplication.shared

        // Markdown rendering strips standalone and inline internal Goal comments
        let sample = """
        Tous les critères sont validés.

        <!-- GOAL_COMPLETE -->
        """
        let rendered = KanbanMarkdownRenderer.render(sample, style: .init(treatFirstLineAsTitle: false)).string
        XCTAssertTrue(rendered.contains("Tous les critères sont validés."))
        XCTAssertFalse(rendered.contains("GOAL_COMPLETE"))
        XCTAssertFalse(rendered.contains("<!--"))

        let cancelledSample = "Objectif arrêté à la demande de l’utilisateur. <!-- GOAL_CANCELLED -->"
        let renderedCancelled = KanbanMarkdownRenderer.render(cancelledSample, style: .init(treatFirstLineAsTitle: false)).string
        XCTAssertTrue(renderedCancelled.contains("Objectif arrêté"))
        XCTAssertFalse(renderedCancelled.contains("GOAL_CANCELLED"))

        // Fenced code blocks mentioning the marker as documentation remain intact
        let withCodeFence = """
        Exemple :
        ```html
        <!-- GOAL_COMPLETE -->
        ```
        <!-- GOAL_COMPLETE -->
        """
        let strippedFence = KanbanMarkdownRenderer.strippingInternalGoalComments(from: withCodeFence)
        XCTAssertTrue(strippedFence.contains("```html\n<!-- GOAL_COMPLETE -->\n```"))
        XCTAssertEqual(strippedFence.components(separatedBy: "GOAL_COMPLETE").count - 1, 1)

        // ChatableMessageRowView hides a message containing only the internal comment
        let onlyMarkerRow = ChatableMessageRowView(message: ChatableMessage(role: .assistant, text: "<!-- GOAL_COMPLETE -->"))
        XCTAssertTrue(onlyMarkerRow.isHidden)

        // Voice overlay strips internal comments from assistant responses
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        overlay.update(phase: .assistantSpeaking, isMuted: false)
        overlay.updateAssistantResponse("Mission terminée.\n<!-- GOAL_COMPLETE -->", isStreaming: false)
        XCTAssertEqual(overlay.content, .response("Mission terminée."))

        // TTS cleaner & speech feed never speak internal HTML comments
        let spokenComplete = CTOSpeechTextCleaner.sentences(from: "Tests verts et commit prêt.\n<!-- GOAL_COMPLETE -->")
        XCTAssertEqual(spokenComplete, ["Tests verts et commit prêt."])
        let spokenCancelled = CTOSpeechTextCleaner.sentences(from: "D’accord, j’annule l’objectif. <!-- GOAL_CANCELLED -->")
        XCTAssertEqual(spokenCancelled, ["D’accord, j’annule l’objectif."])
        XCTAssertTrue(CTOSpeechTextCleaner.sentences(from: "<!-- GOAL_COMPLETE -->").isEmpty)

        var feed = CTOSpeechFeed()
        let streamed = feed.sentences(in: "C’est terminé.\n<!-- GOAL_COMPLETE -->", isComplete: true)
        XCTAssertEqual(streamed, ["C’est terminé."])
    }

    // MARK: - 6. Visual snapshots of the voice pill with Annuler button

    @MainActor func testRenderVoicePillCancelSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"], !directory.isEmpty else {
            return
        }
        _ = NSApplication.shared

        let appearances: [(String, NSAppearance.Name)] = [
            ("light", .aqua),
            ("dark", .darkAqua),
        ]

        for (name, appearanceName) in appearances {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            NSApp.appearance = appearance

            func captureOverlay(
                _ filename: String,
                text: String,
                intent: CTOVoiceDictationIntent,
                canvasSize: NSSize
            ) throws {
                let overlay = CTOVoiceOverlayController()
                defer { overlay.hide() }
                overlay.updateDictationIntent(intent)
                overlay.presentEditableDraft(text, mode: .autoGrace, graceDuration: 1.2, intent: intent)
                // Let the countdown tick slightly so the progress bar shows an in-progress fraction (~75%)
                settle(0.28)
                overlay.refreshThemeColors()

                let canvas = NSView(frame: NSRect(origin: .zero, size: canvasSize))
                WorkspaceTheme.fill(canvas, color: WorkspaceTheme.canvas)
                if let overlayContent = overlay.panel.contentView {
                    overlayContent.removeFromSuperview()
                    overlayContent.frame = NSRect(
                        x: floor((canvasSize.width - overlay.panel.frame.width) / 2),
                        y: floor((canvasSize.height - overlay.panel.frame.height) / 2),
                        width: overlay.panel.frame.width,
                        height: overlay.panel.frame.height
                    )
                    canvas.addSubview(overlayContent)
                }

                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: canvasSize),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.appearance = appearance
                window.contentView = canvas
                canvas.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
                canvas.cacheDisplay(in: canvas.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("\(filename)-\(name).png")
                )
                window.contentView = nil
            }

            try captureOverlay(
                "voice-pill-grace-cancel",
                text: "Lance les tests unitaires sur Termiable et vérifie le build",
                intent: .standard,
                canvasSize: NSSize(width: 520, height: 100)
            )
            try captureOverlay(
                "voice-pill-goal-grace-cancel",
                text: "Corrige l’annulation vocale avec délai de grâce",
                intent: .goal,
                canvasSize: NSSize(width: 580, height: 100)
            )
        }
    }
}

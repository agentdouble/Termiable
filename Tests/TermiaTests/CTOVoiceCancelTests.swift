import AppKit
import AppUI
import XCTest
@testable import Termia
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

        // Voice overlay stays compact and never renders agent responses alongside the icon
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        overlay.update(phase: .assistantSpeaking, isMuted: false)
        overlay.updateAssistantResponse("Mission terminée.\n<!-- GOAL_COMPLETE -->", isStreaming: false)
        XCTAssertEqual(overlay.content, .none)
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertTrue(overlay.textArea.text.isEmpty)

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

    // MARK: - 6. Toggle mode (Standard & Goal), key-repeat, pill × cancel, Escape cancel & mid-recording mode switch

    @MainActor func testToggleModeStandardAndGoalShortcutsAndKeyRepeat() throws {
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
            triggerMode: .pushToTalk,
            pushToTalkMode: .toggle,
            pushToTalkKey: .rightOption,
            goalPushToTalkKey: optionG,
            reviewMode: .immediate
        )
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .focused
        defer { tab.engine.stop() }

        // Standard shortcut (Right Option): 1st press starts, release keeps recording, 2nd press stops & sends
        var t = ProcessInfo.processInfo.systemUptime
        let optDown1 = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [.option], timestamp: t)
        tab.engine.handlePushToTalkKeyEvent(optDown1)
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .dictationLocked)
        XCTAssertEqual(tab.engine.activeDictationIntent, .standard)

        t += 0.1
        let optUp1 = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [], timestamp: t)
        tab.engine.handlePushToTalkKeyEvent(optUp1)
        settle(0.05)
        XCTAssertEqual(tab.engine.phase, .dictationLocked, "Releasing key in toggle mode must keep recording")
        XCTAssertTrue(tab.transcriptions.isEmpty)

        t += 0.5
        let optDown2 = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [.option], timestamp: t)
        tab.engine.handlePushToTalkKeyEvent(optDown2)
        settle(0.05)
        XCTAssertEqual(tab.transcriptions.count, 1)

        t += 0.1
        let optUp2 = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [], timestamp: t)
        tab.engine.handlePushToTalkKeyEvent(optUp2)
        tab.transcriptions[0]("Vérifie le statut Git")
        settle(0.03)
        XCTAssertEqual(tab.sent, ["Vérifie le statut Git"])

        // Goal shortcut (⌥ G): Right Option down followed by G takes over as Goal, key-repeats ignored, 2nd ⌥ G stops & sends /goal
        t += 0.5
        let optDownGoal = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [.option], timestamp: t)
        let gDown1 = try makeKeyEvent(type: .keyDown, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t + 0.02)
        let gRepeat1 = try makeKeyEvent(type: .keyDown, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t + 0.15, isRepeat: true)
        let gUp1 = try makeKeyEvent(type: .keyUp, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t + 0.25)
        let optUpGoal = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [], timestamp: t + 0.3)

        tab.engine.handlePushToTalkKeyEvent(optDownGoal)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(gDown1))
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(gRepeat1), "Key-repeat must be swallowed without stopping")
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .dictationLocked)
        XCTAssertEqual(tab.engine.activeDictationIntent, .goal)
        XCTAssertEqual(tab.transcriptions.count, 1)

        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(gUp1))
        tab.engine.handlePushToTalkKeyEvent(optUpGoal)
        settle(0.05)
        XCTAssertEqual(tab.engine.phase, .dictationLocked, "Releasing Goal shortcut in toggle mode keeps recording")

        // 2nd press of ⌥ G stops and transcribes in Goal mode; key-repeat on 2nd press must not restart
        t += 0.8
        let optDownGoal2 = try makeKeyEvent(type: .flagsChanged, keyCode: 61, modifiers: [.option], timestamp: t)
        let gDown2 = try makeKeyEvent(type: .keyDown, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t + 0.02)
        let gRepeat2 = try makeKeyEvent(type: .keyDown, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t + 0.15, isRepeat: true)
        let gUp2 = try makeKeyEvent(type: .keyUp, keyCode: 5, modifiers: [.option], characters: "g", timestamp: t + 0.25)

        tab.engine.handlePushToTalkKeyEvent(optDownGoal2)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(gDown2))
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(gRepeat2))
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(gUp2))
        settle(0.05)
        XCTAssertEqual(tab.transcriptions.count, 2)
        tab.transcriptions[1]("Ajoute le mode bascule")
        settle(0.03)
        XCTAssertEqual(tab.sent, ["Vérifie le statut Git", "/goal Ajoute le mode bascule"])
        XCTAssertEqual(tab.engine.phase, .readyToToggle(CTOVoiceKeyBinding.rightOption.displayLabel))
    }

    @MainActor func testFloatingPillCancelButtonWorksNonActivatingAndModeSwitchMidRecordingDiscards() throws {
        _ = NSApplication.shared
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(
            triggerMode: .pushToTalk,
            pushToTalkMode: .toggle,
            pushToTalkKey: .rightOption,
            reviewMode: .autoGrace
        )
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .focused
        let overlay = CTOVoiceOverlayController()
        defer { tab.engine.stop(); overlay.hide() }

        var cancelCount = 0
        overlay.onCancelRecording = {
            tab.engine.cancelActiveDictation()
        }
        tab.engine.onDictationCancelled = {
            cancelCount += 1
            overlay.cancelCurrentDraft()
            overlay.hide()
        }

        // Verify non-activating panel and first-click-without-focus-stealing button properties
        XCTAssertTrue(overlay.panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(overlay.panel.becomesKeyOnlyIfNeeded)
        XCTAssertFalse(overlay.panel.canBecomeMain)
        XCTAssertTrue(overlay.cancelRecordingButton.acceptsFirstMouse(for: nil))
        XCTAssertFalse(overlay.cancelRecordingButton.mouseDownCanMoveWindow)
        XCTAssertFalse(overlay.cancelRecordingButton.needsPanelToBecomeKey)

        // Start toggle recording -> pill shows clickable × button
        var t = ProcessInfo.processInfo.systemUptime
        tab.engine.pressPushToTalk(at: t)
        tab.engine.releasePushToTalk(at: t + 0.08)
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .dictationLocked)
        overlay.update(phase: tab.engine.phase, isMuted: false)
        overlay.show()
        XCTAssertFalse(overlay.cancelRecordingButton.isHidden)
        XCTAssertTrue(overlay.panel.isVisible)

        // Click × on the pill -> cancels cleanly with nothing transcribed or sent
        overlay.cancelRecordingButton.performClick(nil)
        settle(0.05)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertFalse(overlay.panel.isVisible)
        XCTAssertEqual(tab.engine.phase, .readyToToggle(CTOVoiceKeyBinding.rightOption.displayLabel))
        XCTAssertTrue(tab.transcriptions.isEmpty)
        XCTAssertTrue(tab.sent.isEmpty)

        // Start another toggle recording and cancel via Escape
        t += 0.5
        tab.engine.pressPushToTalk(at: t)
        tab.engine.releasePushToTalk(at: t + 0.08)
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .dictationLocked)
        let esc = try makeKeyEvent(type: .keyDown, keyCode: 53, characters: "\u{1B}", timestamp: t + 0.2)
        XCTAssertTrue(tab.engine.handlePushToTalkKeyEvent(esc))
        settle(0.05)
        XCTAssertEqual(cancelCount, 2)
        XCTAssertTrue(tab.transcriptions.isEmpty)

        // Switching mode mid-recording cleanly discards the recording and updates idle phase
        t += 0.5
        tab.engine.pressPushToTalk(at: t)
        tab.engine.releasePushToTalk(at: t + 0.08)
        settle(0.03)
        XCTAssertEqual(tab.engine.phase, .dictationLocked)
        var updated = prefs
        updated.pushToTalkMode = .holdToTalk
        tab.engine.updatePreferences(updated)
        settle(0.05)
        XCTAssertEqual(tab.engine.phase, .readyToHold(CTOVoiceKeyBinding.rightOption.displayLabel))
        XCTAssertTrue(tab.transcriptions.isEmpty)
    }

    @MainActor func testMainSettingsShortcutsPaneExposesPushToTalkModeSelector() throws {
        _ = NSApplication.shared
        let suite = "Termia.ToggleModeSettings.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = TermiaSettings(defaults: defaults)
        let controller = SettingsController(settings: settings)
        controller.view.setFrameSize(NSSize(width: 720, height: 600))
        controller.select(.shortcuts)
        controller.view.layoutSubtreeIfNeeded()

        func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants(of:)) }
        let modePopup = try XCTUnwrap(descendants(of: controller.view).first {
            $0.accessibilityIdentifier() == "settings.voiceShortcut.mode"
        } as? NSPopUpButton)
        XCTAssertEqual(modePopup.selectedItem?.representedObject as? String, CTOVoicePushToTalkMode.holdToTalk.rawValue)

        let toggleIdx = try XCTUnwrap(modePopup.itemArray.firstIndex {
            ($0.representedObject as? String) == CTOVoicePushToTalkMode.toggle.rawValue
        })
        modePopup.selectItem(at: toggleIdx)
        modePopup.sendAction(modePopup.action, to: modePopup.target)
        XCTAssertEqual(settings.ctoVoicePreferences.pushToTalkMode, .toggle)
        XCTAssertEqual(CTOVoicePreferences.load(from: defaults).pushToTalkMode, .toggle)
    }

    // MARK: - 7. Compact orange recording indicator: persistence, clamping, window level & Record button

    @MainActor func testCompactOrangeRecordingIndicatorPositionPersistenceClampingAndWindowLevel() throws {
        _ = NSApplication.shared
        let suite = "Termia.CompactVoiceOverlay.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let overlay = CTOVoiceOverlayController(defaults: defaults)
        defer { overlay.hide() }

        // Always-on-top across all Spaces & fullscreen apps, draggable without stealing focus
        XCTAssertEqual(overlay.panel.level, .statusBar)
        XCTAssertTrue(overlay.panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(overlay.panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(overlay.panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(overlay.panel.isMovableByWindowBackground)
        XCTAssertFalse(overlay.panel.hidesOnDeactivate)
        XCTAssertTrue(overlay.panel.becomesKeyOnlyIfNeeded)
        XCTAssertTrue(overlay.icon.acceptsFirstMouse(for: nil))

        // Tiny orange voice-reactive bars during recording (no transcript bloat)
        overlay.update(phase: .userSpeaking, isMuted: false)
        overlay.updateLiveTranscript("Phrase longue qui ne doit pas agrandir la pilule pendant la dictée")
        overlay.show()
        XCTAssertFalse(overlay.icon.speakingMeter.isHidden)
        XCTAssertEqual(overlay.icon.speakingMeter.mode, .recording)
        XCTAssertEqual(overlay.icon.speakingMeter.barHeights.count, 5)
        XCTAssertTrue(overlay.textArea.isHidden)
        XCTAssertLessThanOrEqual(overlay.panel.frame.width, 64)
        XCTAssertLessThanOrEqual(overlay.panel.frame.height, 30)

        let quietMax = overlay.icon.speakingMeter.barHeights.max() ?? 0
        overlay.updateLevel(0.92)
        let loudMax = overlay.icon.speakingMeter.barHeights.max() ?? 0
        XCTAssertGreaterThan(loudMax, quietMax + 3.0, "Orange bars must react dynamically to microphone level")

        // Dragging saves anchor persistently in UserDefaults
        let draggedOrigin = NSPoint(x: 320, y: 240)
        overlay.panel.setFrameOrigin(draggedOrigin)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: overlay.panel)
        let persisted = try XCTUnwrap(defaults.array(forKey: CTOVoiceOverlayController.anchorDefaultsKey) as? [Double])
        XCTAssertEqual(persisted.count, 2)
        XCTAssertEqual(persisted[0], Double(overlay.savedAnchor.x), accuracy: 0.5)
        XCTAssertEqual(persisted[1], Double(overlay.savedAnchor.y), accuracy: 0.5)

        // Fresh overlay restores the saved position
        let restored = CTOVoiceOverlayController(defaults: defaults)
        defer { restored.hide() }
        restored.update(phase: .userSpeaking, isMuted: false)
        restored.show()
        XCTAssertEqual(restored.savedAnchor.x, overlay.savedAnchor.x, accuracy: 0.5)
        XCTAssertEqual(restored.savedAnchor.y, overlay.savedAnchor.y, accuracy: 0.5)

        // Off-screen saved anchor is clamped cleanly into the visible screen
        defaults.set([99999.0, -9999.0], forKey: CTOVoiceOverlayController.anchorDefaultsKey)
        let clamped = CTOVoiceOverlayController(defaults: defaults)
        defer { clamped.hide() }
        clamped.update(phase: .userSpeaking, isMuted: false)
        clamped.show()
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertTrue(visible.contains(clamped.panel.frame), "Off-screen anchor must clamp inside visible screen")
    }

    @MainActor func testRecordButtonShowsFloatingIndicatorImmediately() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-record-btn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tab = ChatableTabState(directory: dir.path, agent: .claude, mode: .cto)
        let view = ChatableView(
            state: tab,
            connection: nil,
            transcriptStore: ChatableTranscriptStore(url: dir.appendingPathComponent("t.json"))
        )
        defer { view.setVoiceModeEnabled(false) }

        XCTAssertNil(view.voiceOverlay)
        view.voiceModeButton.performClick(nil)
        settle(0.05)

        let overlay = try XCTUnwrap(view.voiceOverlay)
        XCTAssertTrue(overlay.isVisible)
        XCTAssertTrue(overlay.panel.isVisible)
        XCTAssertEqual(overlay.panel.level, .statusBar)

        view.voiceModeButton.performClick(nil)
        settle(0.05)
        XCTAssertFalse(overlay.isVisible)
        XCTAssertFalse(overlay.panel.isVisible)
    }

    @MainActor func testFloatingOverlayNeverDisplaysAgentResponseOrParasiticTextAcrossAllPhases() {
        _ = NSApplication.shared
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        overlay.show()

        let phases: [CTOVoicePhase] = [
            .starting("Préparation du micro…"),
            .listening,
            .readyToHold("Option droite (⌥)"),
            .readyToToggle("Option droite (⌥)"),
            .userSpeaking,
            .dictationLocked,
            .transcribing,
            .thinking,
            .assistantSpeaking,
            .muted,
        ]

        for phase in phases {
            overlay.update(phase: phase, isMuted: phase == .muted)
            overlay.updateLiveTranscript("Transcription en cours qui ne doit pas s’afficher")
            overlay.updateAssistantResponse("Réponse détaillée de l’agent CTO qui ne doit jamais apparaître à côté de l’icône.", isStreaming: true)
            overlay.updateAssistantResponse("Réponse finale de l’agent CTO.", isStreaming: false)
            overlay.updateActiveWorkersCount(3)

            XCTAssertEqual(overlay.content, .none, "Phase \(phase) must never render text content")
            XCTAssertTrue(overlay.textArea.isHidden, "Text area must stay hidden during phase \(phase)")
            XCTAssertTrue(overlay.textArea.text.isEmpty, "Text area must stay empty during phase \(phase)")
            XCTAssertLessThanOrEqual(overlay.panel.frame.width, 64, "Overlay must stay ultra-compact during phase \(phase)")
            XCTAssertLessThanOrEqual(overlay.panel.frame.height, 30, "Overlay height must stay compact during phase \(phase)")
        }
    }

    // MARK: - 8. Visual snapshots of the compact orange recording pill, grace cancel, and Settings selector

    @MainActor func testRenderVoicePillCancelSnapshots() throws {
        guard let directory = ProcessInfo.processInfo.environment["CTO_SNAPSHOT_DIR"], !directory.isEmpty else {
            return
        }
        _ = NSApplication.shared
        defer { NSApp.appearance = nil }

        let appearances: [(String, NSAppearance.Name)] = [
            ("light", .aqua),
            ("dark", .darkAqua),
        ]

        let optionG = CTOVoiceKeyBinding(
            keyCode: 5,
            isModifierOnly: false,
            modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
            displayLabel: "⌥ G"
        )

        for (name, appearanceName) in appearances {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            NSApp.appearance = appearance

            func captureView(_ view: NSView, _ filename: String, size: NSSize) throws {
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: size),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.appearance = appearance
                window.contentView = view
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("\(filename)-\(name).png")
                )
                window.contentView = nil
            }

            func captureOverlay(
                _ filename: String,
                setup: (CTOVoiceOverlayController) -> Void,
                canvasSize: NSSize
            ) throws {
                let overlay = CTOVoiceOverlayController()
                defer { overlay.hide() }
                setup(overlay)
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
                try captureView(canvas, filename, size: canvasSize)
            }

            // 1. Ultra-compact orange voice-reactive recording pill (standard & Goal)
            try captureOverlay(
                "voice-pill-recording-cancel",
                setup: { overlay in
                    overlay.updateDictationIntent(.standard)
                    overlay.update(phase: .dictationLocked, isMuted: false)
                    overlay.updateLiveTranscript("Lance les tests unitaires sur Termiable")
                    overlay.updateLevel(0.88)
                    overlay.icon.speakingMeter.advance(dt: 0.06)
                    overlay.icon.speakingMeter.advance(dt: 0.06)
                },
                canvasSize: NSSize(width: 140, height: 68)
            )
            try captureOverlay(
                "voice-pill-goal-recording-cancel",
                setup: { overlay in
                    overlay.updateDictationIntent(.goal)
                    overlay.update(phase: .dictationLocked, isMuted: false)
                    overlay.updateLiveTranscript("Ajoute le mode bascule avec croix d’annulation")
                    overlay.updateLevel(0.84)
                    overlay.icon.speakingMeter.advance(dt: 0.06)
                    overlay.icon.speakingMeter.advance(dt: 0.06)
                },
                canvasSize: NSSize(width: 200, height: 68)
            )

            // 2. Voice pill during grace countdown with Annuler button
            try captureOverlay(
                "voice-pill-grace-cancel",
                setup: { overlay in
                    overlay.updateDictationIntent(.standard)
                    overlay.presentEditableDraft("Lance les tests unitaires sur Termiable et vérifie le build", mode: .autoGrace, graceDuration: 1.2, intent: .standard)
                    settle(0.28)
                },
                canvasSize: NSSize(width: 520, height: 100)
            )
            try captureOverlay(
                "voice-pill-goal-grace-cancel",
                setup: { overlay in
                    overlay.updateDictationIntent(.goal)
                    overlay.presentEditableDraft("Corrige l’annulation vocale avec délai de grâce", mode: .autoGrace, graceDuration: 1.2, intent: .goal)
                    settle(0.28)
                },
                canvasSize: NSSize(width: 580, height: 100)
            )

            // 3. CTO Voice Settings popover with Toggle mode selected
            let voicePrefs = CTOVoicePreferences(
                triggerMode: .pushToTalk,
                pushToTalkMode: .toggle,
                pushToTalkKey: .rightOption,
                goalPushToTalkKey: optionG
            )
            let voiceSettings = CTOVoiceSettingsController(preferences: voicePrefs, capabilities: CTOVoiceCapabilities())
            try captureView(voiceSettings.view, "voice-settings-toggle-mode", size: CTOVoiceSettingsController.preferredSize)

            // 4. Main macOS Settings -> Raccourcis with Toggle mode selected
            let suite = "Termia.ToggleSnapshot.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = TermiaSettings(defaults: defaults)
            settings.ctoVoicePreferences = voicePrefs
            let settingsController = SettingsController(settings: settings)
            settingsController.select(.shortcuts)
            try captureView(settingsController.view, "settings-shortcuts-toggle-mode", size: NSSize(width: 760, height: 520))
        }
    }
}

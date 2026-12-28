import XCTest
@testable import ChatableModule

final class CTODictationRouterTests: XCTestCase {
    private let floor = CTOSpeechFloor()
    private let router = CTODictationRouter()
    private let pushToTalk = CTOVoicePreferences(reviewMode: .immediate)
    private let doubleTap = CTOVoicePreferences(doubleTapToLock: true, reviewMode: .immediate)
    private let handsFree = CTOVoicePreferences(triggerMode: .handsFreeVAD, reviewMode: .immediate, silenceDuration: 0.1)
    private var time: TimeInterval = ProcessInfo.processInfo.systemUptime

    private func settle(_ duration: TimeInterval = 0.02) { RunLoop.main.run(until: Date().addingTimeInterval(duration)) }

    private func tabs(_ preferences: CTOVoicePreferences) -> (FakeVoiceTab, FakeVoiceTab) {
        (FakeVoiceTab(preferences, floor: floor, router: router), FakeVoiceTab(preferences, floor: floor, router: router))
    }

    /// Like the key monitors: every tab receives the same event, in either order.
    private func press(_ tabs: FakeVoiceTab..., after delay: TimeInterval = 0.05) {
        time += delay
        tabs.forEach { $0.engine.pressPushToTalk(at: time) }
    }

    private func release(_ tabs: FakeVoiceTab..., after delay: TimeInterval) {
        time += delay
        tabs.forEach { $0.engine.releasePushToTalk(at: time) }
    }

    private func hear(_ probability: Float, _ tabs: FakeVoiceTab...) {
        tabs.forEach { $0.engine.handleVADProbability(probability) }
    }

    func testOnlyTheVisibleTabReceivesAHeldDictation() {
        let (a, b) = tabs(pushToTalk)
        defer { a.engine.stop(); b.engine.stop() }
        for (shown, hidden) in [(a, b), (b, a)] {
            (shown.visibility, hidden.visibility) = (.visible, .hidden)
            press(a, b, after: 1)
            release(a, b, after: 1)
            settle(0.35)
            XCTAssertEqual(shown.transcriptions.count, 1)
            XCTAssertEqual(hidden.transcriptions.count, hidden.sent.count, "Nothing new in the hidden tab")
            shown.transcriptions[0]("Lance les tests")
            XCTAssertEqual(shown.sent, ["Lance les tests"])
        }
        XCTAssertEqual(a.sent.count + b.sent.count, 2)
    }

    func testInTheBackgroundTheLastTabUsedReceivesTheDictation() {
        let (a, b) = tabs(pushToTalk)
        defer { a.engine.stop(); b.engine.stop() }
        a.visibility = .visible
        router.refresh()
        a.visibility = .hidden
        press(b, a)
        release(b, a, after: 1)
        settle(0.35)
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 0])
        a.transcriptions[0]("Un")

        // That tab closes: the one used before takes over.
        a.engine.stop()
        press(b, after: 1)
        release(b, after: 1)
        settle(0.35)
        XCTAssertEqual(b.transcriptions.count, 1)
    }

    func testTheFocusedTabWinsWhenTwoAreSideBySide() {
        let (a, b) = tabs(pushToTalk)
        defer { a.engine.stop(); b.engine.stop() }
        (a.visibility, b.visibility) = (.focused, .visible)
        press(a, b)
        release(a, b, after: 1)
        settle(0.35)
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 0])
    }

    func testChangingTabsDuringADictationDoesNotChangeItsRecipient() {
        let (a, b) = tabs(pushToTalk)
        defer { a.engine.stop(); b.engine.stop() }
        a.visibility = .visible
        press(a, b)
        (a.visibility, b.visibility) = (.hidden, .visible)
        router.refresh()
        release(a, b, after: 1)
        settle(0.35)
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 0])
        // The next one goes to the tab now visible, even before the first text is back.
        press(a, b)
        release(a, b, after: 1)
        settle(0.35)
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 1])
        a.transcriptions[0]("Premier")
        b.transcriptions[0]("Second")
        XCTAssertEqual([a.sent, b.sent], [["Premier"], ["Second"]])
    }

    func testALockedDictationStaysInItsTabUntilTheTapThatEndsIt() {
        for order in [0, 1] {
            let (a, b) = tabs(doubleTap)
            defer { a.engine.stop(); b.engine.stop() }
            // Both orders of the key monitors.
            let all = order == 0 ? (a, b) : (b, a)
            func tap() { press(all.0, all.1); release(all.0, all.1, after: 0.05) }
            a.visibility = .visible
            time = ProcessInfo.processInfo.systemUptime
            tap(); tap()
            settle()
            XCTAssertEqual([a.engine.phase == .dictationLocked, b.engine.phase == .dictationLocked], [true, false])
            (a.visibility, b.visibility) = (.hidden, .visible)
            router.refresh()

            // The press that cancels in one tab must not start a dictation in the visible one.
            tap()
            press(all.0, all.1)
            release(all.0, all.1, after: 0.05)
            settle(0.4)
            XCTAssertEqual(a.transcriptions.count + b.transcriptions.count, 0)
            XCTAssertEqual([a.engine.phase == .dictationLocked, b.engine.phase == .userSpeaking], [false, false])

            // One tap sends, in the tab where it was dictated.
            (a.visibility, b.visibility) = (.visible, .hidden)
            time = ProcessInfo.processInfo.systemUptime
            tap(); tap()
            (a.visibility, b.visibility) = (.hidden, .visible)
            router.refresh()
            tap()
            settle(0.8)
            XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 0])
        }
    }

    func testClosingTheRecipientCancelsTheDictationForGood() {
        let (a, b) = tabs(pushToTalk)
        defer { b.engine.stop() }
        a.visibility = .visible
        press(a, b)
        b.reply("Autre onglet.")
        settle()
        XCTAssertEqual(b.voice.asked, [])
        a.engine.stop()
        release(a, b, after: 1)
        settle(0.35)
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [0, 0])
        XCTAssertEqual(b.voice.asked, ["Autre onglet."], "The voice no longer waits")

        // Closed during the transcription: the late text is ignored.
        a.engine.activate()
        press(a, b, after: 1)
        release(a, b, after: 1)
        settle(0.35)
        a.engine.stop()
        a.transcriptions[0]("Trop tard")
        settle()
        XCTAssertEqual(a.sent + b.sent, [])
        press(b, after: 1)
        release(b, after: 1)
        settle(0.35)
        XCTAssertEqual(b.transcriptions.count, 1)
    }

    func testHandsFreeSentenceIsHeardByASingleTab() {
        let (a, b) = tabs(handsFree)
        defer { a.engine.stop(); b.engine.stop() }
        a.visibility = .visible
        router.refresh()
        hear(0.9, b, a)
        settle(0.3)
        // Another tab comes forward while the user is speaking.
        (a.visibility, b.visibility) = (.hidden, .visible)
        router.refresh()
        hear(0.9, b, a)
        settle(0.15)
        hear(0.05, b, a)
        settle()
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 0])

        // The visible tab listens to the next sentence, after a silence.
        for _ in 0..<6 { hear(0.05, b, a); settle(0.12) }
        hear(0.9, b, a)
        settle(0.3)
        hear(0.9, b, a)
        settle(0.15)
        hear(0.05, b, a)
        settle()
        XCTAssertEqual([a.transcriptions.count, b.transcriptions.count], [1, 1])
    }

    func testTheEndOfASentenceBegunInAClosedTabIsNotSentElsewhere() {
        let (a, b) = tabs(handsFree)
        defer { b.engine.stop() }
        a.visibility = .visible
        router.refresh()
        hear(0.9, b, a)
        settle(0.1)
        a.engine.stop()
        for _ in 0..<4 { hear(0.9, b); settle(0.1) }
        for _ in 0..<3 { hear(0.05, b); settle(0.1) }
        XCTAssertEqual(a.transcriptions.count + b.transcriptions.count, 0)
        XCTAssertNotEqual(b.engine.phase, .userSpeaking)
    }

    // MARK: Overlay

    /// Wired as in `ChatableView`.
    @MainActor private func overlay(for tab: FakeVoiceTab) -> CTOVoiceOverlayController {
        let overlay = CTOVoiceOverlayController()
        overlay.isOnStage = tab.engine.isOnStage
        tab.engine.onStageChanged = { [weak overlay] in overlay?.isOnStage = $0 }
        overlay.onPendingDraftChanged = { [weak tab] in tab?.engine.hasDraftInReview = $0 }
        overlay.onCountdownChanged = { [weak tab] in tab?.engine.isDraftAboutToBeSent = $0 }
        overlay.onSendDraft = { [weak tab] in tab?.sent.append($0) }
        overlay.show()
        return overlay
    }

    @MainActor func testOneOverlayAtATimeFollowsTheDictation() {
        _ = NSApplication.shared
        let (a, b) = tabs(pushToTalk)
        let (overA, overB) = (overlay(for: a), overlay(for: b))
        defer { a.engine.stop(); b.engine.stop(); overA.hide(); overB.hide() }
        func shown() -> [Bool] { [overA.panel.isVisible, overB.panel.isVisible] }

        a.visibility = .visible
        router.refresh()
        XCTAssertEqual(shown(), [true, false])
        press(a, b)
        (a.visibility, b.visibility) = (.hidden, .visible)
        router.refresh()
        XCTAssertEqual(shown(), [true, false], "The overlay stays with the dictation")
        release(a, b, after: 1)
        settle(0.35)
        a.transcriptions[0]("")
        XCTAssertEqual(shown(), [false, true])

        // A countdown hidden by a new dictation elsewhere sends its text once, right away.
        overA.presentEditableDraft("Lance les tests", mode: .autoGrace, graceDuration: 5)
        XCTAssertEqual(shown(), [true, false])
        press(a, b, after: 1)
        XCTAssertEqual(shown(), [false, true])
        XCTAssertEqual(a.sent, ["Lance les tests"])
        // A draft to review by hand waits for its turn instead of being lost.
        overA.presentEditableDraft("À relire", mode: .manual)
        XCTAssertEqual(shown(), [false, true])
        release(a, b, after: 0.05) // too short: discarded
        XCTAssertEqual(shown(), [true, false])
        overA.confirmCurrentDraft()
        XCTAssertEqual(a.sent, ["Lance les tests", "À relire"])
        XCTAssertEqual(shown(), [false, true])
    }

    func testSettingsAreSharedBetweenTabs() {
        let (a, b) = tabs(pushToTalk)
        defer { a.engine.stop(); b.engine.stop() }
        router.sharePreferences(handsFree, from: UUID())
        XCTAssertEqual([a.engine.preferences.triggerMode, b.engine.preferences.triggerMode], [.handsFreeVAD, .handsFreeVAD])
    }
}

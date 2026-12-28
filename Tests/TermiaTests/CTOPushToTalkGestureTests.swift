import AppKit
import XCTest
@testable import ChatableModule

final class CTOPushToTalkGestureTests: XCTestCase {
    private typealias Action = CTOPushToTalkGesture.Action

    /// Presses for `hold` seconds and returns the decisions of the press and of the release.
    private func tap(_ gesture: inout CTOPushToTalkGesture, at time: TimeInterval, hold: TimeInterval = 0.08) -> [Action] {
        gesture.press(at: time) + gesture.release(at: time + hold)
    }

    private func lockedGesture() -> CTOPushToTalkGesture {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        XCTAssertEqual(tap(&gesture, at: 0), [.start])
        XCTAssertEqual(tap(&gesture, at: 0.2), [.lock])
        XCTAssertTrue(gesture.isLocked)
        return gesture
    }

    // MARK: - Option off

    func testDisabledOptionKeepsHoldToTalk() {
        var gesture = CTOPushToTalkGesture()
        XCTAssertEqual(gesture.press(at: 0), [.start])
        XCTAssertTrue(gesture.isHolding)
        XCTAssertEqual(gesture.release(at: 0.2), [.send(withTail: true)])
        XCTAssertFalse(gesture.isRecording)
    }

    func testDisabledOptionNeverLocksOnDoubleTap() {
        var gesture = CTOPushToTalkGesture()
        XCTAssertEqual(tap(&gesture, at: 0), [.start, .discard])
        XCTAssertNil(gesture.deadline)
        XCTAssertEqual(tap(&gesture, at: 0.15), [.start, .discard])
        XCTAssertFalse(gesture.isRecording)
    }

    // MARK: - Double tap to start

    func testDoubleTapLocksTheRecording() {
        var gesture = lockedGesture()
        XCTAssertNil(gesture.deadline)
        XCTAssertEqual(gesture.expire(at: 300), [])
        XCTAssertTrue(gesture.isLocked)
    }

    func testSecondPressHeldLongStaysLockedAfterRelease() {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        _ = tap(&gesture, at: 0)
        XCTAssertEqual(gesture.press(at: 0.2), [.lock])
        XCTAssertEqual(gesture.release(at: 3), [])
        XCTAssertTrue(gesture.isLocked)
    }

    func testLoneQuickTapIsDiscarded() throws {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        XCTAssertEqual(tap(&gesture, at: 0), [.start])
        let deadline = try XCTUnwrap(gesture.deadline)
        XCTAssertEqual(gesture.expire(at: deadline - 0.01), [])
        XCTAssertEqual(gesture.expire(at: deadline + 0.01), [.discard])
        XCTAssertFalse(gesture.isRecording)
    }

    func testTapsTooFarApartDoNotLock() {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        XCTAssertEqual(tap(&gesture, at: 0), [.start])
        // The timer did not run yet: the press settles the first tap itself.
        XCTAssertEqual(gesture.press(at: 0.5), [.discard, .start])
        XCTAssertTrue(gesture.isHolding)
    }

    // MARK: - Hold, with the option on

    func testHoldStillSendsOnRelease() {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        XCTAssertEqual(gesture.press(at: 0), [.start])
        XCTAssertEqual(gesture.release(at: 2), [.send(withTail: true)])
        XCTAssertNil(gesture.deadline)
        // A new press right after is a new recording, not a lock.
        XCTAssertEqual(gesture.press(at: 2.1), [.start])
        XCTAssertTrue(gesture.isHolding)
    }

    func testShortWordIsSentWhenNoSecondTapFollows() {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        XCTAssertEqual(tap(&gesture, at: 0, hold: 0.22), [.start])
        XCTAssertEqual(gesture.expire(at: 0.6), [.send(withTail: false)])
        XCTAssertFalse(gesture.isRecording)
    }

    func testInterruptedHoldIsDiscarded() {
        var gesture = CTOPushToTalkGesture(isDoubleTapEnabled: true)
        _ = gesture.press(at: 0)
        XCTAssertEqual(gesture.interruptPress(), [.discard])
        XCTAssertEqual(gesture.release(at: 0.1), [])
        XCTAssertFalse(gesture.isRecording)
    }

    // MARK: - Locked recording

    func testSingleTapSendsOnlyAfterTheWindow() throws {
        var gesture = lockedGesture()
        XCTAssertEqual(tap(&gesture, at: 10), [])
        let deadline = try XCTUnwrap(gesture.deadline)
        XCTAssertEqual(deadline, 10.08 + CTOPushToTalkGesture.doubleTapWindow, accuracy: 0.0001)
        XCTAssertEqual(gesture.expire(at: deadline - 0.01), [])
        XCTAssertEqual(gesture.expire(at: deadline + 0.01), [.send(withTail: false)])
        XCTAssertEqual(gesture.expire(at: deadline + 1), [])
        XCTAssertFalse(gesture.isRecording)
    }

    func testDoubleTapCancelsWithoutEverSending() {
        var gesture = lockedGesture()
        var actions = tap(&gesture, at: 10)
        actions += tap(&gesture, at: 10.3)
        actions += gesture.expire(at: 20)
        XCTAssertEqual(actions, [.discard])
        XCTAssertFalse(gesture.isRecording)
    }

    func testLongPressSendsOnRelease() {
        var gesture = lockedGesture()
        XCTAssertEqual(gesture.press(at: 10), [])
        XCTAssertNil(gesture.deadline)
        XCTAssertEqual(gesture.release(at: 11), [.send(withTail: true)])
        XCTAssertFalse(gesture.isRecording)
    }

    func testLatePressSendsThenStartsANewRecording() {
        var gesture = lockedGesture()
        _ = tap(&gesture, at: 10)
        XCTAssertEqual(gesture.press(at: 10.6), [.send(withTail: false), .start])
        XCTAssertTrue(gesture.isHolding)
    }

    func testNewRecordingRightAfterACancel() {
        var gesture = lockedGesture()
        _ = tap(&gesture, at: 10)
        XCTAssertEqual(tap(&gesture, at: 10.2), [.discard])
        XCTAssertEqual(tap(&gesture, at: 10.4), [.start])
        XCTAssertEqual(tap(&gesture, at: 10.6), [.lock])
        XCTAssertTrue(gesture.isLocked)
    }

    func testShortcutWithTheKeyDoesNotStopTheDictation() {
        var gesture = lockedGesture()
        XCTAssertEqual(gesture.press(at: 10), [])
        XCTAssertEqual(gesture.interruptPress(), [])
        XCTAssertEqual(gesture.release(at: 10.1), [])
        XCTAssertNil(gesture.deadline)
        XCTAssertTrue(gesture.isLocked)
        // Typing without the key changes nothing either.
        XCTAssertEqual(gesture.interruptPress(), [])
        XCTAssertTrue(gesture.isLocked)
    }

    func testRepeatedPressAndStrayReleaseAreIgnored() {
        var gesture = lockedGesture()
        XCTAssertEqual(gesture.release(at: 5), [])
        XCTAssertEqual(gesture.press(at: 10), [])
        XCTAssertEqual(gesture.press(at: 10.05), [])
        XCTAssertEqual(gesture.release(at: 10.1), [])
        XCTAssertEqual(gesture.expire(at: 11), [.send(withTail: false)])
    }

    func testResetForgetsAPendingSend() {
        var gesture = lockedGesture()
        _ = tap(&gesture, at: 10)
        gesture.reset()
        XCTAssertNil(gesture.deadline)
        XCTAssertEqual(gesture.expire(at: 20), [])
        XCTAssertEqual(gesture.press(at: 21), [.start])
    }

    // MARK: - Setting

    func testPreferenceIsOffByDefaultAndPersists() throws {
        let suite = "Mimpli.CTODoubleTap.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = CTOVoicePreferences.load(from: defaults)
        XCTAssertFalse(preferences.doubleTapToLock)
        preferences.doubleTapToLock = true
        preferences.save(to: defaults)
        XCTAssertTrue(CTOVoicePreferences.load(from: defaults).doubleTapToLock)
    }

    @MainActor func testSettingsCheckboxChangesThePreference() throws {
        _ = NSApplication.shared
        let controller = CTOVoiceSettingsController(preferences: CTOVoicePreferences(), capabilities: CTOVoiceCapabilities())
        var received: CTOVoicePreferences?
        controller.onPreferencesChanged = { received = $0 }
        controller.view.layoutSubtreeIfNeeded()
        let stack = try XCTUnwrap(controller.view.subviews.first as? NSStackView)
        let checkbox = try XCTUnwrap(stack.arrangedSubviews.first {
            $0.accessibilityIdentifier() == "chatable.voice.doubleTap"
        } as? NSButton)
        XCTAssertEqual(checkbox.state, .off)
        checkbox.performClick(nil)
        XCTAssertEqual(received?.doubleTapToLock, true)
        XCTAssertLessThanOrEqual(stack.fittingSize.height + 24, CTOVoiceSettingsController.preferredSize.height)
        XCTAssertLessThanOrEqual(checkbox.fittingSize.width, CTOVoiceSettingsController.preferredSize.width - 28)
    }
}

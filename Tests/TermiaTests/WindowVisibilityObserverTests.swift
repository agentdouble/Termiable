import AppKit
import XCTest
@testable import Termia

final class WindowVisibilityObserverTests: XCTestCase {
    private final class MockVisibilityWindow: NSWindow {
        var simulatedOcclusionState: NSWindow.OcclusionState
        var simulatedMiniaturized: Bool

        override var occlusionState: NSWindow.OcclusionState {
            simulatedOcclusionState
        }

        override var isMiniaturized: Bool {
            simulatedMiniaturized
        }

        init(
            occlusionState: NSWindow.OcclusionState = .visible,
            isMiniaturized: Bool = false
        ) {
            self.simulatedOcclusionState = occlusionState
            self.simulatedMiniaturized = isMiniaturized
            super.init(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            isReleasedWhenClosed = false
        }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    func testInitialStateAndAttachToVisibleWindow() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }

        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [])

        observer.attach(to: window)

        XCTAssertTrue(observer.isVisible)
        XCTAssertEqual(transitions, [true])
    }

    func testAttachToOccludedOrMiniaturizedWindowDoesNotFireTransition() {
        let occluded = MockVisibilityWindow(occlusionState: [], isMiniaturized: false)
        let miniaturized = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: true)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }

        observer.attach(to: occluded)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [])

        observer.attach(to: miniaturized)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [])
    }

    func testOcclusionStateTransitions() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }
        observer.attach(to: window)

        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(observer.isVisible)

        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(observer.isVisible)

        XCTAssertEqual(transitions, [true, false, true])
    }

    func testMiniaturizeAndDeminiaturizeTransitions() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }
        observer.attach(to: window)

        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(observer.isVisible)

        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertTrue(observer.isVisible)

        XCTAssertEqual(transitions, [true, false, true])
    }

    func testDuplicateAndNoOpNotificationsAreSuppressed() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }
        observer.attach(to: window)

        // Repeated notifications while already visible should not re-fire.
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertEqual(transitions, [true])

        // Transition to occluded.
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [true, false])

        // Repeated occlusion, miniaturize while occluded, and deminiaturize while still occluded.
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [true, false])

        // Returning to visible fires once.
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(observer.isVisible)
        XCTAssertEqual(transitions, [true, false, true])
    }

    func testNotificationsFromOtherWindowsAreIgnored() {
        let windowA = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        let windowB = MockVisibilityWindow(occlusionState: [], isMiniaturized: true)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }
        observer.attach(to: windowA)

        windowA.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: windowB)
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: windowB)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: nil)

        XCTAssertTrue(observer.isVisible)
        XCTAssertEqual(transitions, [true])
    }

    func testDetachRemovesObserversAndTransitionsToFalse() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }
        observer.attach(to: window)

        observer.attach(to: nil)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [true, false])

        // Detaching again is a no-op.
        observer.detach()
        XCTAssertEqual(transitions, [true, false])

        // Subsequent notifications from the old window must be ignored.
        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)

        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [true, false])
    }

    func testReattachSwapsObserversWithoutLeakingOldWindow() {
        let windowA = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        let windowB = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }

        observer.attach(to: windowA)
        XCTAssertEqual(transitions, [true])

        // Moving to another visible window keeps visibility true without redundant callback.
        observer.attach(to: windowB)
        XCTAssertTrue(observer.isVisible)
        XCTAssertEqual(transitions, [true])

        // Notifications on windowA must no longer affect the observer.
        windowA.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: windowA)
        XCTAssertTrue(observer.isVisible)
        XCTAssertEqual(transitions, [true])

        // Notifications on windowB do affect the observer.
        windowB.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: windowB)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [true, false])

        // Re-attaching to occluded windowA keeps visibility false and stops observing windowB.
        observer.attach(to: windowA)
        windowB.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: windowB)
        XCTAssertFalse(observer.isVisible)
        XCTAssertEqual(transitions, [true, false])

        windowA.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: windowA)
        XCTAssertTrue(observer.isVisible)
        XCTAssertEqual(transitions, [true, false, true])
    }

    func testReattachToSameWindowDoesNotDuplicateObservers() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var transitions: [Bool] = []
        let observer = WindowVisibilityObserver { transitions.append($0) }

        observer.attach(to: window)
        observer.attach(to: window)

        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)

        XCTAssertEqual(transitions, [true, false, true])
    }

    func testDeinitRemovesObservers() {
        let window = MockVisibilityWindow(occlusionState: .visible, isMiniaturized: false)
        var callbackCount = 0

        autoreleasepool {
            let observer = WindowVisibilityObserver { _ in callbackCount += 1 }
            observer.attach(to: window)
            XCTAssertEqual(callbackCount, 1)
        }

        window.simulatedOcclusionState = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        window.simulatedMiniaturized = false
        window.simulatedOcclusionState = .visible
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)

        XCTAssertEqual(callbackCount, 1)
    }
}

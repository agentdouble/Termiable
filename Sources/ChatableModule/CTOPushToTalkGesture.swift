import Foundation

/// Turns presses and releases of the Push-to-Talk key into dictation decisions.
///
/// In `.holdToTalk` mode, holding the key records until it is released; with `isDoubleTapEnabled`,
/// a double tap records hands-free, then one tap sends the dictation and a double tap throws it away.
/// In `.toggle` mode, a first press starts recording hands-free and a second press stops and sends it.
/// Pure and driven by timestamps: the owner calls `expire(at:)` once `deadline` has passed.
public struct CTOPushToTalkGesture: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case start
        /// The current recording goes on without holding the key.
        case lock
        /// `withTail` keeps the microphone open a little longer, because the key was released just now.
        case send(withTail: Bool)
        case discard
    }

    private enum State: Equatable, Sendable {
        case idle
        case holding(since: TimeInterval)
        /// Released quickly: a second press locks the recording.
        case tapped(releasedAt: TimeInterval, held: TimeInterval)
        case locked
        /// Toggle mode: recording hands-free until the next press.
        /// `justStarted` stays true until the initial key press is released so a modifier chord can still cancel it.
        case toggled(justStarted: Bool)
        /// Pressed during a locked recording, not released yet.
        case stopping(since: TimeInterval)
        /// One tap during a locked recording: a second press cancels, otherwise the dictation is sent.
        case stopTapped(releasedAt: TimeInterval)
    }

    /// Longest time between the release of a tap and the next press, and longest hold that counts as a tap.
    public static let doubleTapWindow: TimeInterval = 0.28
    /// A shorter hold is an accident, not a sentence.
    public static let minimumHold: TimeInterval = 0.18

    public var mode: CTOVoicePushToTalkMode
    public var isDoubleTapEnabled: Bool
    public private(set) var isKeyDown = false
    private var state: State = .idle

    public init(mode: CTOVoicePushToTalkMode = .holdToTalk, isDoubleTapEnabled: Bool = false) {
        self.mode = mode
        self.isDoubleTapEnabled = isDoubleTapEnabled
    }

    public var isRecording: Bool { state != .idle }

    public var isHolding: Bool {
        if case .holding = state { return true }
        return false
    }

    /// True while the initial key press is still held down (hold-to-talk or initial toggle press),
    /// so another key pressed with a modifier-only shortcut can take over cleanly.
    public var isInterruptibleInitialPress: Bool {
        guard isKeyDown else { return false }
        switch state {
        case .holding, .toggled(justStarted: true): return true
        default: return false
        }
    }

    public var isLocked: Bool {
        switch state {
        case .locked, .toggled, .stopping, .stopTapped: return true
        case .idle, .holding, .tapped: return false
        }
    }

    /// When the current tap stops waiting for a second one.
    public var deadline: TimeInterval? {
        switch state {
        case .tapped(let releasedAt, _), .stopTapped(let releasedAt): return releasedAt + Self.doubleTapWindow
        case .idle, .holding, .locked, .toggled, .stopping: return nil
        }
    }

    public mutating func press(at time: TimeInterval) -> [Action] {
        // The timer can be late: a press after the window never belongs to the previous tap.
        let expired = expire(at: time)
        // Ignore key-repeat / duplicate presses until the key is actually released.
        guard !isKeyDown else { return expired }
        isKeyDown = true
        if mode == .toggle {
            switch state {
            case .idle:
                state = .toggled(justStarted: true)
                return expired + [.start, .lock]
            case .toggled:
                state = .idle
                return [.send(withTail: false)]
            case .holding, .tapped, .locked, .stopping, .stopTapped:
                state = .idle
                return [.send(withTail: false)]
            }
        }
        switch state {
        case .idle:
            state = .holding(since: time)
            return expired + [.start]
        case .tapped:
            state = .locked
            return [.lock]
        case .locked:
            state = .stopping(since: time)
            return []
        case .stopTapped:
            state = .idle
            return [.discard]
        case .holding, .stopping, .toggled:
            return []
        }
    }

    public mutating func release(at time: TimeInterval) -> [Action] {
        guard isKeyDown else { return [] }
        isKeyDown = false
        switch state {
        case .holding(let since):
            let held = time - since
            if isDoubleTapEnabled, held < Self.doubleTapWindow {
                state = .tapped(releasedAt: time, held: held)
                return []
            }
            state = .idle
            return [held < Self.minimumHold ? .discard : .send(withTail: true)]
        case .stopping(let since):
            if time - since < Self.doubleTapWindow {
                state = .stopTapped(releasedAt: time)
                return []
            }
            state = .idle
            return [.send(withTail: true)]
        case .toggled:
            state = .toggled(justStarted: false)
            return []
        case .idle, .tapped, .locked, .stopTapped:
            return []
        }
    }

    /// Settles a tap that was not followed by a second one.
    public mutating func expire(at time: TimeInterval) -> [Action] {
        guard let deadline, time > deadline else { return [] }
        defer { state = .idle }
        if case .tapped(_, let held) = state, held < Self.minimumHold { return [.discard] }
        return [.send(withTail: false)]
    }

    /// Escape, or another key typed with the Push-to-Talk modifier: the hold was not meant to speak.
    /// A locked or active toggled recording goes on, so shortcuts still work while dictating.
    public mutating func interruptPress() -> [Action] {
        guard isKeyDown else { return [] }
        switch state {
        case .holding, .toggled(justStarted: true):
            reset()
            return [.discard]
        case .stopping:
            state = .locked
            return []
        case .idle, .tapped, .locked, .toggled(justStarted: false), .stopTapped:
            return []
        }
    }

    /// Forgets the current gesture; the owner drops the recording itself.
    public mutating func reset() {
        state = .idle
        isKeyDown = false
    }
}

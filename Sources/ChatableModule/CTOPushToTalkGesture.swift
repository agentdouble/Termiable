import Foundation

/// Turns presses and releases of the Push-to-Talk key into dictation decisions.
///
/// Holding the key records until it is released. With `isDoubleTapEnabled`, a double tap records hands-free;
/// then one tap sends the dictation and a double tap throws it away.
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
        /// Pressed during a locked recording, not released yet.
        case stopping(since: TimeInterval)
        /// One tap during a locked recording: a second press cancels, otherwise the dictation is sent.
        case stopTapped(releasedAt: TimeInterval)
    }

    /// Longest time between the release of a tap and the next press, and longest hold that counts as a tap.
    public static let doubleTapWindow: TimeInterval = 0.28
    /// A shorter hold is an accident, not a sentence.
    public static let minimumHold: TimeInterval = 0.18

    public var isDoubleTapEnabled: Bool
    public private(set) var isKeyDown = false
    private var state: State = .idle

    public init(isDoubleTapEnabled: Bool = false) {
        self.isDoubleTapEnabled = isDoubleTapEnabled
    }

    public var isRecording: Bool { state != .idle }

    public var isHolding: Bool {
        if case .holding = state { return true }
        return false
    }

    public var isLocked: Bool {
        switch state {
        case .locked, .stopping, .stopTapped: return true
        case .idle, .holding, .tapped: return false
        }
    }

    /// When the current tap stops waiting for a second one.
    public var deadline: TimeInterval? {
        switch state {
        case .tapped(let releasedAt, _), .stopTapped(let releasedAt): return releasedAt + Self.doubleTapWindow
        case .idle, .holding, .locked, .stopping: return nil
        }
    }

    public mutating func press(at time: TimeInterval) -> [Action] {
        // The timer can be late: a press after the window never belongs to the previous tap.
        let expired = expire(at: time)
        // While recording, a second press without a release is not a new tap.
        guard !isRecording || !isKeyDown else { return expired }
        isKeyDown = true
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
        case .holding, .stopping:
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
    /// A locked recording goes on, so shortcuts still work while dictating.
    public mutating func interruptPress() -> [Action] {
        guard isKeyDown else { return [] }
        switch state {
        case .holding:
            reset()
            return [.discard]
        case .stopping:
            state = .locked
            return []
        case .idle, .tapped, .locked, .stopTapped:
            return []
        }
    }

    /// Forgets the current gesture; the owner drops the recording itself.
    public mutating func reset() {
        state = .idle
        isKeyDown = false
    }
}

import AppKit

/// How a CTO tab is shown when a dictation starts.
public enum CTOTabVisibility: Int, Sendable {
    /// Hidden, or in a window that is not the active one.
    case hidden
    case visible
    /// Visible, with the keyboard focus: tells apart two CTO tabs side by side.
    case focused
}

/// Gives each dictation to a single CTO tab, for the whole app: the one visible in the active window, otherwise the
/// last one used with its voice mode on. The choice holds until the recording ends. Also decides whose overlay is shown.
/// Used from the main queue, except `isRecipient`, `begin` and `end`, which the audio thread may call.
final class CTODictationRouter: @unchecked Sendable {
    static let shared = CTODictationRouter()

    /// What a tab is doing, from the least to the most worth showing.
    enum Activity: Int { case idle, speaking, transcribing, reviewing, recording }

    enum Event: Equatable {
        /// This tab's overlay is the one to show, or no longer is.
        case stage(Bool)
        /// The voice settings were changed from another tab or from macOS Settings.
        case preferences(CTOVoicePreferences)
        /// Temporarily suspends or resumes voice hotkeys across all active tabs while recording a shortcut.
        case hotkeysSuspended(Bool)
    }

    private struct Member {
        let visibility: () -> CTOTabVisibility
        let onEvent: (Event) -> Void
        var activity = Activity.idle
    }

    private var members: [UUID: Member] = [:]
    /// Tabs with an active voice mode, the last one used first.
    private var recent: [UUID] = []
    private var stage: UUID?
    private var lastPress: (time: TimeInterval, recipient: UUID?)?
    private var windowObservers: [NSObjectProtocol] = []

    private let lock = NSLock()
    private var owner: UUID?
    private var nextRecipient: UUID?

    deinit { windowObservers.forEach(NotificationCenter.default.removeObserver) }

    // MARK: Members

    func join(_ id: UUID, visibility: @escaping () -> CTOTabVisibility, onEvent: @escaping (Event) -> Void) {
        observeWindows()
        members[id] = Member(visibility: visibility, onEvent: onEvent)
        use(id)
        refresh()
        onEvent(.stage(stage == id))
    }

    /// Whatever the tab was recording is over.
    func leave(_ id: UUID) {
        guard members.removeValue(forKey: id) != nil else { return }
        recent.removeAll { $0 == id }
        end(by: id)
        refresh()
    }

    func sharePreferences(_ preferences: CTOVoicePreferences, from id: UUID) {
        for (other, member) in members where other != id { member.onEvent(.preferences(preferences)) }
    }

    func broadcastPreferences(_ preferences: CTOVoicePreferences) {
        for member in members.values { member.onEvent(.preferences(preferences)) }
    }

    func setHotkeysSuspended(_ suspended: Bool) {
        for member in members.values { member.onEvent(.hotkeysSuspended(suspended)) }
    }

    // MARK: Recipient

    /// Every tab sees the same key press, and the first one may already end its dictation: they all get one answer.
    func recipient(forPressAt time: TimeInterval) -> UUID? {
        if let lastPress, lastPress.time == time { return lastPress.recipient }
        refresh()
        let recipient = lock.withLock { owner ?? nextRecipient }
        lastPress = (time, recipient)
        return recipient
    }

    func isRecipient(_ id: UUID) -> Bool { lock.withLock { (owner ?? nextRecipient) == id } }

    /// Starts a dictation, unless another tab is the one listening.
    func begin(by id: UUID) -> Bool {
        lock.withLock {
            guard (owner ?? nextRecipient) == id else { return false }
            owner = id
            return true
        }
    }

    func end(by id: UUID) {
        lock.withLock { if owner == id { owner = nil } }
    }

    /// Follows the tab the user is looking at. It stays the recipient once Termiable is in the background.
    func refresh() {
        let shown = recent.compactMap { id in members[id].map { (id: id, visibility: $0.visibility()) } }
        if let id = (shown.first { $0.visibility == .focused } ?? shown.first { $0.visibility == .visible })?.id { use(id) }
        lock.withLock { nextRecipient = recent.first }
        updateStage()
    }

    private func use(_ id: UUID) {
        guard recent.first != id else { return }
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
    }

    private func observeWindows() {
        guard windowObservers.isEmpty else { return }
        // `didUpdate` follows every event handled by the app: a click in another tab or split included.
        windowObservers = [NSWindow.didUpdateNotification, NSWindow.didBecomeKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.members.count > 1 else { return }
                self.refresh()
            }
        }
    }

    // MARK: Overlay

    func setActivity(_ activity: Activity, of id: UUID) {
        guard members[id] != nil, members[id]?.activity != activity else { return }
        members[id]?.activity = activity
        updateStage()
    }

    private func updateStage() {
        let ranked = recent.enumerated().max { lhs, rhs in
            let (left, right) = (members[lhs.element]?.activity ?? .idle, members[rhs.element]?.activity ?? .idle)
            return (left.rawValue, -lhs.offset) < (right.rawValue, -rhs.offset)
        }
        let previous = stage
        guard ranked?.element != previous else { return }
        stage = ranked?.element
        // The former overlay leaves first. Its tab may react at once, hence the comparison with the current stage.
        if let previous { members[previous]?.onEvent(.stage(stage == previous)) }
        if let current = stage { members[current]?.onEvent(.stage(true)) }
    }
}

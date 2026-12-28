import Foundation

/// What reads sentences aloud for one CTO tab.
protocol CTOSpeechOutput: AnyObject {
    /// Sound starts or stops being heard.
    var onSpeakingChanged: ((Bool) -> Void)? { get set }
    /// Real-time normalized playback energy (`0...1`) while speech is audible.
    var onAudioLevelChanged: ((Float) -> Void)? { get set }
    /// Everything given to `enqueue` has been read.
    var onDrained: (() -> Void)? { get set }
    /// False while the voice is still loading.
    func canSpeak(with preferences: CTOVoicePreferences) -> Bool
    func enqueue(_ sentences: [String], preferences: CTOVoicePreferences)
    /// Silent as soon as it returns; drops what was not read.
    func stop()
}

/// Decides who speaks, for every CTO tab of the app: one voice at a time, replies in the order they were
/// written, and none while the user is dictating. Used from the main queue only.
final class CTOSpeechFloor: @unchecked Sendable {
    static let shared = CTOSpeechFloor()

    enum Event: Equatable {
        /// This tab starts or stops being heard.
        case speaking(Bool)
        /// Any tab, this one included, starts or stops being heard.
        case roomVoice(Bool)
        /// The user spoke over this reply: the rest of it must not be read.
        case cut(reply: UUID)
    }

    private struct Member {
        let output: CTOSpeechOutput
        let onEvent: (Event) -> Void
    }

    private struct Reply {
        let id: UUID
        let member: UUID
        let preferences: CTOVoicePreferences
        var sentences: [String]
        var isHeard = false
    }

    private var members: [UUID: Member] = [:]
    /// Dictations in progress, with the time after which each one stops counting whatever happens.
    private var holds: [UUID: TimeInterval] = [:]
    private var waiting: [Reply] = []
    private var current: Reply?
    private var isUpdateScheduled = false

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Members

    func join(_ id: UUID, output: CTOSpeechOutput, onEvent: @escaping (Event) -> Void) {
        members[id] = Member(output: output, onEvent: onEvent)
        output.onSpeakingChanged = { [weak self] in self?.speakingChanged($0, member: id) }
        output.onDrained = { [weak self] in self?.drained(member: id) }
    }

    func leave(_ id: UUID) {
        guard members[id] != nil else { return }
        interrupt(member: id)
        holds[id] = nil
        members[id] = nil
        scheduleUpdate()
    }

    // MARK: Dictation

    /// Nobody speaks until `deadline`, or until the member clears it with `nil`.
    func hold(until deadline: TimeInterval?, by member: UUID) {
        guard members[member] != nil, holds[member] != deadline else { return }
        holds[member] = deadline
        guard let deadline else { return scheduleUpdate() }
        guard deadline > Self.now else { return scheduleUpdate() }
        yieldFloor()
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline - Self.now + 0.01) { [weak self] in self?.update() }
    }

    // MARK: Speech

    func say(_ sentences: [String], reply: UUID, member: UUID, preferences: CTOVoicePreferences) {
        guard !sentences.isEmpty, let output = members[member]?.output else { return }
        if current?.id == reply {
            current?.sentences += sentences
            output.enqueue(sentences, preferences: preferences)
        } else if let index = waiting.firstIndex(where: { $0.id == reply }) {
            waiting[index].sentences += sentences
        } else {
            waiting.append(Reply(id: reply, member: member, preferences: preferences, sentences: sentences))
            scheduleUpdate()
        }
    }

    /// Reads a sentence before everything else, instead of what is being read.
    func sayFirst(_ sentence: String, reply: UUID, member: UUID, preferences: CTOVoicePreferences) {
        yieldFloor()
        waiting.removeAll { $0.id == reply }
        waiting.insert(Reply(id: reply, member: member, preferences: preferences, sentences: [sentence]), at: 0)
        scheduleUpdate()
    }

    /// Silences a tab and forgets what it had left to say. Returns the replies concerned.
    @discardableResult
    func interrupt(member: UUID) -> Set<UUID> {
        drop { $0.member == member }
    }

    @discardableResult
    func drop(reply: UUID) -> Set<UUID> {
        drop { $0.id == reply }
    }

    private func drop(where matches: (Reply) -> Bool) -> Set<UUID> {
        var dropped = Set(waiting.filter(matches).map(\.id))
        waiting.removeAll(where: matches)
        if let reply = current, matches(reply) {
            dropped.insert(reply.id)
            current = nil
            members[reply.member]?.output.stop()
            scheduleUpdate()
        }
        return dropped
    }

    /// Stops the voice: a reply that was already heard is cut, one that was not is read again later.
    func yieldFloor(ifHeldBy member: UUID? = nil) {
        guard let reply = current, member == nil || reply.member == member else { return }
        current = nil
        members[reply.member]?.output.stop()
        if reply.isHeard {
            members[reply.member]?.onEvent(.cut(reply: reply.id))
        } else {
            waiting.insert(reply, at: 0)
        }
        scheduleUpdate()
    }

    /// Waits for the next turn of the run loop: a dictation that ends often leads at once to another reason to wait.
    func scheduleUpdate() {
        guard !isUpdateScheduled else { return }
        isUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.isUpdateScheduled = false
            self?.update()
        }
    }

    private func update() {
        let now = Self.now
        holds = holds.filter { $0.value > now }
        guard holds.isEmpty, current == nil,
              // A tab whose voice is still loading must not keep the others waiting.
              let index = waiting.firstIndex(where: { members[$0.member]?.output.canSpeak(with: $0.preferences) == true })
        else { return }
        let reply = waiting.remove(at: index)
        current = reply
        members[reply.member]?.output.enqueue(reply.sentences, preferences: reply.preferences)
    }

    private func speakingChanged(_ speaking: Bool, member: UUID) {
        if speaking, current?.member == member { current?.isHeard = true }
        members[member]?.onEvent(.speaking(speaking))
        for other in members.values { other.onEvent(.roomVoice(speaking)) }
    }

    private func drained(member: UUID) {
        guard current?.member == member else { return }
        current = nil
        scheduleUpdate()
    }
}

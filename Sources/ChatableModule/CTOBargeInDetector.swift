import Foundation

/// Notices, in hands-free mode, that the user speaks while CTO is being read aloud. The microphone hears the
/// loudspeakers too, so a voice only counts when it is clearly louder than the reading itself.
struct CTOBargeInDetector: Sendable {
    static let speechProbability: Float = 0.6
    static let minimumLevel: Float = 0.015
    static let echoRatio: Float = 2.5
    static let requiredDuration: TimeInterval = 0.2
    /// Time spent listening to the reading alone, to know how loud it is.
    static let settlingDuration: TimeInterval = 0.6

    private var startedAt: TimeInterval?
    private var previousTime: TimeInterval = 0
    private var level: Float = 0
    private var echo: Float = 0
    private var evidence: TimeInterval = 0

    mutating func readingStarted(at now: TimeInterval) {
        self = CTOBargeInDetector()
        startedAt = now
        previousTime = now
    }

    mutating func process(probability: Float, level rawLevel: Float, at now: TimeInterval) -> Bool {
        guard let startedAt else { return false }
        let elapsed = min(0.1, max(0, now - previousTime))
        previousTime = now
        level += (rawLevel - level) * 0.4
        if now - startedAt < Self.settlingDuration {
            echo = max(echo, level)
            return false
        }
        if probability >= Self.speechProbability, level > max(Self.minimumLevel, echo * Self.echoRatio) {
            evidence += elapsed
        } else {
            // Syllables leave short gaps: they weaken the evidence without erasing it.
            evidence = max(0, evidence - elapsed / 2)
            echo = max(echo * 0.99, echo + (level - echo) * 0.1)
        }
        return evidence >= Self.requiredDuration
    }
}

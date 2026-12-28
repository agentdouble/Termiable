import XCTest
@testable import ChatableModule

/// Reads nothing aloud: records what each tab was asked to say, and when it was silenced.
final class FakeVoice: CTOSpeechOutput {
    var onSpeakingChanged: ((Bool) -> Void)?
    var onAudioLevelChanged: ((Float) -> Void)?
    var onDrained: (() -> Void)?
    var isLoaded = true
    private(set) var asked: [String] = []
    private(set) var isPlaying = false
    private var hasWork = false

    func canSpeak(with preferences: CTOVoicePreferences) -> Bool { isLoaded }

    func enqueue(_ sentences: [String], preferences: CTOVoicePreferences) {
        asked += sentences
        hasWork = true
    }

    func stop() {
        hasWork = false
        setPlaying(false)
    }

    func startSound() {
        XCTAssertTrue(hasWork)
        setPlaying(true)
    }

    func finish() {
        XCTAssertTrue(hasWork)
        hasWork = false
        setPlaying(false)
        onDrained?()
    }

    func emitLevel(_ level: Float) {
        onAudioLevelChanged?(level)
    }

    private func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        if !playing { onAudioLevelChanged?(0) }
        onSpeakingChanged?(playing)
    }
}

/// An active voice mode without microphone, whose transcriptions are answered by the test.
final class FakeVoiceTab {
    let voice = FakeVoice()
    let engine: CTOVoiceEngine
    var sent: [String] = []
    var transcriptions: [(String) -> Void] = []
    var visibility = CTOTabVisibility.hidden

    init(_ preferences: CTOVoicePreferences, floor: CTOSpeechFloor, router: CTODictationRouter) {
        engine = CTOVoiceEngine(preferences: preferences, speechOutput: voice, speechFloor: floor, dictationRouter: router)
        engine.transcriptionForTesting = { [weak self] in self?.transcriptions.append($0) }
        engine.onUtteranceReady = { [weak self] in self?.sent.append($0) }
        engine.tabVisibility = { [weak self] in self?.visibility ?? .hidden }
        engine.activate()
    }

    func reply(_ text: String) {
        engine.setCTOThinking(true)
        engine.setCTOThinking(false)
        engine.speakAssistantReply(text, isComplete: true)
    }

    func press() { engine.pressPushToTalk(at: ProcessInfo.processInfo.systemUptime) }
    func release(heldFor duration: TimeInterval = 1) {
        engine.releasePushToTalk(at: ProcessInfo.processInfo.systemUptime + duration)
    }
}

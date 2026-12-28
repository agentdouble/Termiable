import XCTest
@testable import ChatableModule

/// Reads nothing aloud: records what each tab was asked to say, and when it was silenced.
private final class FakeVoice: CTOSpeechOutput {
    var onSpeakingChanged: ((Bool) -> Void)?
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

    private func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        onSpeakingChanged?(playing)
    }
}

final class CTOSpeechFloorTests: XCTestCase {
    private let floor = CTOSpeechFloor()
    private let preferences = CTOVoicePreferences(reviewMode: .immediate)

    private func settle(_ duration: TimeInterval = 0.02) { RunLoop.main.run(until: Date().addingTimeInterval(duration)) }

    private func after(_ seconds: TimeInterval) -> TimeInterval { ProcessInfo.processInfo.systemUptime + seconds }

    private func join(_ voice: FakeVoice, onEvent: @escaping (CTOSpeechFloor.Event) -> Void = { _ in }) -> UUID {
        let id = UUID()
        floor.join(id, output: voice, onEvent: onEvent)
        return id
    }

    // MARK: Floor

    func testRepliesWaitForTheDictationThenAreReadInOrderOneVoiceAtATime() {
        let (first, second) = (FakeVoice(), FakeVoice())
        let (a, b) = (join(first), join(second))
        let (replyA, replyB) = (UUID(), UUID())
        floor.hold(until: after(10), by: a)
        floor.say(["A1."], reply: replyA, member: a, preferences: preferences)
        floor.say(["B1."], reply: replyB, member: b, preferences: preferences)
        floor.say(["A2."], reply: replyA, member: a, preferences: preferences)
        settle()
        XCTAssertEqual(first.asked + second.asked, [])

        floor.hold(until: nil, by: a)
        settle()
        XCTAssertEqual(first.asked, ["A1.", "A2."])
        XCTAssertEqual(second.asked, [], "One voice at a time")
        first.startSound()
        floor.say(["A3."], reply: replyA, member: a, preferences: preferences)
        XCTAssertEqual(first.asked, ["A1.", "A2.", "A3."])
        first.finish()
        settle()
        XCTAssertEqual(second.asked, ["B1."])
        second.finish()
        settle()
        XCTAssertEqual(first.asked.count + second.asked.count, 4, "Nothing is read twice")
    }

    func testEveryDictationMustEndBeforeAnyoneSpeaks() {
        let voice = FakeVoice()
        let (a, b) = (join(voice), join(FakeVoice()))
        floor.hold(until: after(10), by: a)
        floor.hold(until: after(10), by: b)
        floor.say(["Fini."], reply: UUID(), member: a, preferences: preferences)
        floor.hold(until: nil, by: a)
        settle()
        XCTAssertEqual(voice.asked, [])
        floor.leave(b)
        settle()
        XCTAssertEqual(voice.asked, ["Fini."], "Closing the dictating tab frees the others")
    }

    func testAReplyAlreadyHeardIsCutButAnUnheardOneIsReadLater() {
        let voice = FakeVoice()
        var events: [CTOSpeechFloor.Event] = []
        let a = join(voice) { events.append($0) }
        let (heard, unheard) = (UUID(), UUID())
        floor.say(["Entendue."], reply: heard, member: a, preferences: preferences)
        floor.say(["Pas encore."], reply: unheard, member: a, preferences: preferences)
        settle()
        voice.startSound()
        floor.hold(until: after(10), by: a)
        XCTAssertFalse(voice.isPlaying, "Silent at once")
        XCTAssertTrue(events.contains(.cut(reply: heard)))
        floor.hold(until: nil, by: a)
        settle()
        XCTAssertEqual(voice.asked, ["Entendue.", "Pas encore."])

        // Generated but not heard yet when the user speaks again.
        floor.hold(until: after(10), by: a)
        floor.hold(until: nil, by: a)
        settle()
        XCTAssertEqual(voice.asked, ["Entendue.", "Pas encore.", "Pas encore."])
        XCTAssertFalse(events.contains(.cut(reply: unheard)))
    }

    func testAForgottenDictationStopsBlockingAfterItsDeadline() {
        let voice = FakeVoice()
        let a = join(voice)
        floor.hold(until: after(0.15), by: a)
        floor.say(["Fini."], reply: UUID(), member: a, preferences: preferences)
        settle(0.05)
        XCTAssertEqual(voice.asked, [])
        settle(0.25)
        XCTAssertEqual(voice.asked, ["Fini."])
    }

    func testClosingATabForgetsItsRepliesAndLetsTheNextOneSpeak() {
        let (closing, other) = (FakeVoice(), FakeVoice())
        let (a, b) = (join(closing), join(other))
        floor.say(["A."], reply: UUID(), member: a, preferences: preferences)
        floor.say(["B."], reply: UUID(), member: b, preferences: preferences)
        settle()
        closing.startSound()
        floor.leave(a)
        XCTAssertFalse(closing.isPlaying)
        settle()
        XCTAssertEqual(other.asked, ["B."])
        floor.say(["Trop tard."], reply: UUID(), member: a, preferences: preferences)
        settle()
        XCTAssertEqual(closing.asked, ["A."])
    }

    func testAVoiceStillLoadingDoesNotKeepOtherTabsWaiting() {
        let (loading, other) = (FakeVoice(), FakeVoice())
        loading.isLoaded = false
        let (a, b) = (join(loading), join(other))
        floor.say(["A."], reply: UUID(), member: a, preferences: preferences)
        floor.say(["B."], reply: UUID(), member: b, preferences: preferences)
        settle()
        XCTAssertEqual(other.asked, ["B."])
        other.finish()
        loading.isLoaded = true
        floor.scheduleUpdate()
        settle()
        XCTAssertEqual(loading.asked, ["A."])
    }

    // MARK: Voice engine

    /// An active voice mode without microphone, whose transcriptions are answered by the test.
    private final class Tab {
        let voice = FakeVoice()
        let engine: CTOVoiceEngine
        var sent: [String] = []
        var transcriptions: [(String) -> Void] = []

        init(_ preferences: CTOVoicePreferences, floor: CTOSpeechFloor) {
            engine = CTOVoiceEngine(preferences: preferences, speechOutput: voice, speechFloor: floor)
            engine.transcriptionForTesting = { [weak self] in self?.transcriptions.append($0) }
            engine.onUtteranceReady = { [weak self] in self?.sent.append($0) }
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

    func testAnnouncementWaitsForTheTranscriptionAndComesBeforeTheNextAnswer() {
        let tab = Tab(preferences, floor: floor)
        let other = Tab(preferences, floor: floor)
        defer { tab.engine.stop(); other.engine.stop() }
        tab.press()
        tab.reply("Le worker a fini.")
        other.reply("Autre onglet.")
        settle()
        tab.release()
        settle(0.35)
        XCTAssertEqual(tab.transcriptions.count, 1)
        XCTAssertEqual(tab.voice.asked + other.voice.asked, [], "The transcription is part of the dictation")

        tab.transcriptions[0]("Lance les tests")
        XCTAssertEqual(tab.sent, ["Lance les tests"])
        tab.reply("Les tests sont lancés.")
        settle()
        XCTAssertEqual(tab.voice.asked, ["Le worker a fini."])
        tab.voice.finish()
        settle()
        XCTAssertEqual(other.voice.asked, ["Autre onglet."])
        other.voice.finish()
        settle()
        XCTAssertEqual(tab.voice.asked, ["Le worker a fini.", "Les tests sont lancés."])
    }

    func testCancelledEmptyAndFailedDictationsReleaseTheVoice() {
        let tab = Tab(preferences, floor: floor)
        defer { tab.engine.stop() }

        tab.press()
        tab.reply("Un.")
        settle()
        XCTAssertEqual(tab.voice.asked, [])
        tab.release(heldFor: 0.05) // too short: discarded
        settle()
        XCTAssertEqual(tab.voice.asked, ["Un."])
        tab.voice.finish()

        tab.press()
        tab.reply("Deux.")
        tab.release()
        settle(0.35)
        tab.transcriptions[0]("")
        settle()
        XCTAssertEqual(tab.voice.asked, ["Un.", "Deux."])
        tab.voice.finish()

        tab.press()
        tab.reply("Trois.")
        tab.engine.failMicrophone("Aucun microphone actif détecté.")
        settle()
        XCTAssertEqual(tab.voice.asked.count, 2, "What was said before the failure is still transcribed")
        tab.transcriptions[1]("Début de phrase")
        settle()
        XCTAssertEqual(tab.sent, ["Début de phrase"])
        XCTAssertEqual(tab.voice.asked, ["Un.", "Deux.", "Trois."])
        tab.voice.finish()

        tab.press()
        tab.reply("Quatre.")
        tab.engine.toggleMute()
        settle()
        XCTAssertEqual(tab.voice.asked.last, "Quatre.")
    }

    func testStoppingTheVoiceModeForgetsItsRepliesAndFreesTheOtherTabs() {
        let tab = Tab(preferences, floor: floor)
        let other = Tab(preferences, floor: floor)
        defer { other.engine.stop() }
        tab.press()
        tab.reply("Perdue.")
        other.reply("Autre onglet.")
        settle()
        tab.engine.stop()
        settle()
        XCTAssertEqual(tab.voice.asked, [])
        XCTAssertEqual(other.voice.asked, ["Autre onglet."])
        other.voice.finish()
        tab.engine.activate()
        settle()
        XCTAssertEqual(tab.voice.asked, [])
        tab.engine.stop()
    }

    func testSpeakingCutsTheReplyBeingReadInAnyTab() {
        let tab = Tab(preferences, floor: floor)
        let other = Tab(preferences, floor: floor)
        defer { tab.engine.stop(); other.engine.stop() }
        other.engine.setCTOThinking(true)
        other.engine.speakAssistantReply("Première phrase. Deuxième", isComplete: false)
        settle()
        other.voice.startSound()
        tab.press()
        XCTAssertFalse(other.voice.isPlaying)
        other.engine.speakAssistantReply("Première phrase. Deuxième phrase.", isComplete: true)
        tab.release(heldFor: 0.05)
        settle()
        XCTAssertEqual(other.voice.asked, ["Première phrase."], "A reply that was cut does not resume")
        other.reply("Suivante.")
        settle()
        XCTAssertEqual(other.voice.asked, ["Première phrase.", "Suivante."])
    }

    func testDraftCountdownKeepsTheVoiceWaiting() {
        let tab = Tab(preferences, floor: floor)
        defer { tab.engine.stop() }
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        overlay.onCountdownChanged = { tab.engine.isDraftAboutToBeSent = $0 }
        overlay.presentEditableDraft("Lance les tests", mode: .autoGrace, graceDuration: 5)
        tab.reply("Le worker a fini.")
        settle()
        XCTAssertEqual(tab.voice.asked, [])
        overlay.cancelCurrentDraft()
        settle()
        XCTAssertEqual(tab.voice.asked, ["Le worker a fini."])
        tab.voice.finish()

        // A draft left open for manual review is no longer a dictation.
        overlay.presentEditableDraft("Lance les tests", mode: .manual)
        tab.reply("Un autre a fini.")
        settle()
        XCTAssertEqual(tab.voice.asked.count, 2)
    }

    func testHandsFreeSentenceSurvivesAReplyThatStartsMeanwhile() {
        let handsFree = CTOVoicePreferences(triggerMode: .handsFreeVAD, reviewMode: .immediate, silenceDuration: 0.1)
        let tab = Tab(handsFree, floor: floor)
        defer { tab.engine.stop() }
        tab.engine.handleVADProbability(0.9)
        settle()
        tab.reply("Le worker a fini.")
        settle(0.3)
        tab.engine.setCTOThinking(true)
        tab.engine.handleVADProbability(0.9)
        settle(0.15)
        tab.engine.handleVADProbability(0.05)
        settle()
        XCTAssertEqual(tab.voice.asked, [])
        XCTAssertEqual(tab.transcriptions.count, 1)
        tab.transcriptions.first?("Bonjour")
        settle()
        XCTAssertEqual(tab.sent, ["Bonjour"])
        XCTAssertEqual(tab.voice.asked, ["Le worker a fini."])
    }

    // MARK: Speaking over CTO, hands-free

    func testOnlyAVoiceLouderThanTheReadingInterruptsIt() {
        /// Time at which the reading is interrupted, with the user speaking from 2 s to 4 s.
        func interruption(echo: Float, user: Float) -> TimeInterval? {
            var detector = CTOBargeInDetector()
            detector.readingStarted(at: 0)
            for step in 1...120 {
                let time = Double(step) * 0.064
                let isUserSpeaking = time >= 2 && time < 4
                // Syllables rise and fall, in the echo as in the voice.
                let wave = Float(0.7 + 0.3 * sin(time * 25))
                let level = (echo + (isUserSpeaking ? user : 0)) * wave
                let probability: Float = echo > 0.01 || isUserSpeaking ? 0.9 : 0.05
                if detector.process(probability: probability, level: level, at: time) { return time }
            }
            return nil
        }
        XCTAssertNil(interruption(echo: 0.05, user: 0), "CTO does not interrupt itself")
        XCTAssertNil(interruption(echo: 0.002, user: 0))
        for (echo, user) in [(Float(0.002), Float(0.05)), (0.03, 0.12)] {
            let time = interruption(echo: echo, user: user)
            XCTAssertNotNil(time)
            XCTAssertLessThan(time ?? 9, 2.8)
        }
    }
}

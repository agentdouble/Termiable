import AVFoundation
import XCTest
@testable import ChatableModule

final class CTOSpeechFloorTests: XCTestCase {
    private let floor = CTOSpeechFloor()
    private let router = CTODictationRouter()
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

    func testAnnouncementWaitsForTheTranscriptionAndComesBeforeTheNextAnswer() {
        let tab = FakeVoiceTab(preferences, floor: floor, router: router)
        let other = FakeVoiceTab(preferences, floor: floor, router: router)
        tab.visibility = .visible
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
        let tab = FakeVoiceTab(preferences, floor: floor, router: router)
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
        let tab = FakeVoiceTab(preferences, floor: floor, router: router)
        let other = FakeVoiceTab(preferences, floor: floor, router: router)
        tab.visibility = .visible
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
        let tab = FakeVoiceTab(preferences, floor: floor, router: router)
        let other = FakeVoiceTab(preferences, floor: floor, router: router)
        tab.visibility = .visible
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
        let tab = FakeVoiceTab(preferences, floor: floor, router: router)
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
        let tab = FakeVoiceTab(handsFree, floor: floor, router: router)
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

    // MARK: TTS audio level & animated speaking bars

    func testSpeechPlayerNormalizedLevelMeasuresRealPCM() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))

        let silent = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        silent.frameLength = 512
        XCTAssertEqual(CTOSpeechPlayer.normalizedLevel(from: silent), 0)

        let speech = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        speech.frameLength = 512
        let ptr = try XCTUnwrap(speech.floatChannelData?[0])
        for i in 0..<512 {
            ptr[i] = 0.14 * sin(Float(i) * 0.2)
        }
        let level = CTOSpeechPlayer.normalizedLevel(from: speech)
        XCTAssertGreaterThan(level, 0.35)
        XCTAssertLessThanOrEqual(level, 1.0)

        XCTAssertGreaterThan(CTOSpeechPlayer.appleUtterancePulseLevel(wordLength: 10),
                             CTOSpeechPlayer.appleUtterancePulseLevel(wordLength: 2))
    }

    func testVoiceEngineForwardsSpeechOutputLevelWhileAssistantSpeaks() {
        let tab = FakeVoiceTab(preferences, floor: floor, router: router)
        defer { tab.engine.stop() }
        var received: [Float] = []
        tab.engine.onSpeechLevelChanged = { received.append($0) }

        // Ignored while CTO is not speaking.
        tab.voice.emitLevel(0.8)
        XCTAssertTrue(received.isEmpty)

        tab.reply("Bonjour.")
        settle()
        tab.voice.startSound()
        tab.voice.emitLevel(0.85)
        XCTAssertGreaterThan(received.last ?? 0, 0.4)

        tab.voice.finish()
        XCTAssertEqual(received.last, 0)
    }

    @MainActor func testVoiceBarAndOverlayAnimateSmoothlyWhenCTOSpeaks() {
        _ = NSApplication.shared
        let bar = CTOVoiceBarView()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 60),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = bar
        bar.layoutSubtreeIfNeeded()

        // Resting / idle phases hide the composer voice bar completely
        for idlePhase: CTOVoicePhase in [.off, .starting("…"), .listening, .readyToHold("⌥"), .thinking, .muted] {
            XCTAssertFalse(CTOVoiceBarView.shouldBeVisible(for: idlePhase), "\(idlePhase) should not show a composer bar")
        }
        for activePhase: CTOVoicePhase in [.userSpeaking, .dictationLocked, .transcribing, .assistantSpeaking, .error("Micro absent")] {
            XCTAssertTrue(CTOVoiceBarView.shouldBeVisible(for: activePhase), "\(activePhase) should show the minimal strip")
        }

        // Resting state
        bar.update(phase: .listening, isMuted: false)
        XCTAssertEqual(bar.levelMeter.mode, .idle)
        XCTAssertTrue(bar.levelMeter.barHeights.allSatisfy { $0 <= 4.0 })
        XCTAssertTrue(bar.transcriptLabel.isHidden)
        XCTAssertTrue(bar.interruptButton.isHidden)

        // Recording shows live transcript only when non-empty (no static help text)
        bar.update(phase: .userSpeaking, isMuted: false)
        XCTAssertTrue(bar.transcriptLabel.isHidden)
        bar.updateTranscript("Lance les tests")
        XCTAssertFalse(bar.transcriptLabel.isHidden)
        XCTAssertEqual(bar.transcriptLabel.stringValue, "Lance les tests")

        // CTO speaks (no superfluous text, organic modulation alive immediately, discreet cut button)
        bar.update(phase: .assistantSpeaking, isMuted: false)
        XCTAssertEqual(bar.levelMeter.mode, .assistantSpeaking)
        XCTAssertTrue(bar.levelMeter.isAnimating)
        XCTAssertTrue(bar.transcriptLabel.isHidden)
        XCTAssertFalse(bar.interruptButton.isHidden)
        let firstPose = bar.levelMeter.barHeights
        XCTAssertTrue(firstPose.contains { $0 > 5.0 })

        bar.levelMeter.advance(dt: 0.12)
        let secondPose = bar.levelMeter.barHeights
        XCTAssertNotEqual(firstPose, secondPose, "Bars should flow organically over time")

        // Real TTS level scales the wave; microphone levels do not hijack it
        bar.updateSpeechLevel(0.95)
        bar.levelMeter.advance(dt: 0.08)
        let loudMax = bar.levelMeter.barHeights.max() ?? 0
        XCTAssertGreaterThan(loudMax, 9.0)
        bar.updateLevel(0.0) // Mic silence must not flatten CTO's speech bars
        XCTAssertEqual(bar.levelMeter.mode, .assistantSpeaking)

        // Overlay shows compact animated speaking bars during .assistantSpeaking
        let overlay = CTOVoiceOverlayController()
        defer { overlay.hide() }
        overlay.update(phase: .assistantSpeaking, isMuted: false)
        XCTAssertEqual(overlay.icon.symbolName, "speaker.wave.2.fill")
        XCTAssertFalse(overlay.icon.speakingMeter.isHidden)
        XCTAssertEqual(overlay.icon.speakingMeter.mode, .assistantSpeaking)
        overlay.updateSpeechLevel(0.85)
        XCTAssertTrue(overlay.icon.speakingMeter.barHeights.contains { $0 > 5.0 })

        // Leaving .assistantSpeaking hides the speaking meter and returns bar to idle
        overlay.update(phase: .listening, isMuted: false)
        XCTAssertTrue(overlay.icon.speakingMeter.isHidden)
        bar.update(phase: .listening, isMuted: false)
        XCTAssertEqual(bar.levelMeter.mode, .idle)
        window.contentView = nil
    }
}

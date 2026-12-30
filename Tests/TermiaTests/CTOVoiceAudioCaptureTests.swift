import AVFoundation
import XCTest
@testable import ChatableModule

/// Deterministic test double for `CTOAudioCaptureBackend` that records call order and simulates
/// macOS VoiceProcessingIO format changes, device incompatibilities, and audio delivery.
private final class FakeAudioCaptureBackend: CTOAudioCaptureBackend {
    enum Step: Equatable {
        case setVoiceProcessing(Bool)
        case setVoiceProcessingBypassed(Bool)
        case configureMinimalOtherAudioDucking
        case inputOutputFormat
        case installInputTap(sampleRate: Double, channels: AVAudioChannelCount)
        case removeInputTap
        case prepare
        case start
        case stop
    }

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var preVPIOFormat: AVAudioFormat
    var postVPIOFormat: AVAudioFormat
    var voiceProcessingError: Error?
    var startError: Error?
    var postConfigChangeDuringSetVoiceProcessing = false

    private(set) var steps: [Step] = []
    private(set) var isVoiceProcessingEnabled = false
    private(set) var isRunning = false
    private(set) var tapHandler: (@Sendable (AVAudioPCMBuffer) -> Void)?

    var isVoiceProcessingBypassed: Bool = true {
        didSet { steps.append(.setVoiceProcessingBypassed(isVoiceProcessingBypassed)) }
    }

    var configurationNotificationObject: AnyObject? { self }

    init(
        preVPIOFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!,
        postVPIOFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    ) {
        self.preVPIOFormat = preVPIOFormat
        self.postVPIOFormat = postVPIOFormat
    }

    func setVoiceProcessingEnabled(_ enabled: Bool) throws {
        steps.append(.setVoiceProcessing(enabled))
        if let voiceProcessingError {
            throw voiceProcessingError
        }
        isVoiceProcessingEnabled = enabled
        if postConfigChangeDuringSetVoiceProcessing {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self)
        }
    }

    func configureMinimalOtherAudioDucking() {
        steps.append(.configureMinimalOtherAudioDucking)
    }

    func inputOutputFormat() -> AVAudioFormat {
        steps.append(.inputOutputFormat)
        return isVoiceProcessingEnabled ? postVPIOFormat : preVPIOFormat
    }

    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) {
        let resolved = format ?? inputOutputFormat()
        steps.append(.installInputTap(sampleRate: resolved.sampleRate, channels: resolved.channelCount))
        tapHandler = handler
    }

    func removeInputTap() {
        steps.append(.removeInputTap)
        tapHandler = nil
    }

    func prepare() {
        steps.append(.prepare)
    }

    func start() throws {
        steps.append(.start)
        if let startError {
            throw startError
        }
        isRunning = true
    }

    func stop() {
        steps.append(.stop)
        isRunning = false
    }
}

final class CTOVoiceAudioCaptureTests: XCTestCase {
    private func settle(_ duration: TimeInterval = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    private func makeFloatBuffer(sampleRate: Double, channels: AVAudioChannelCount, frames: AVAudioFrameCount, amplitude: Float = 0.25) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for ch in 0..<Int(channels) {
            guard let ptr = buffer.floatChannelData?[ch] else { continue }
            for i in 0..<Int(frames) {
                ptr[i] = amplitude * sin(2 * .pi * 440 * Float(i) / Float(sampleRate))
            }
        }
        return buffer
    }

    // MARK: - Voice Processing Configuration & Fallback

    func testVoiceProcessingIsEnabledAndNotBypassedBeforeReadingFormat() throws {
        let backend = FakeAudioCaptureBackend(
            preVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!,
            postVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        )
        let result = CTOVoiceAudioCaptureSession.start(backendFactory: { backend }, onBuffer: { _ in })
        let session = try result.get()
        defer { session.stop() }

        XCTAssertTrue(session.isVoiceProcessingActive)
        XCTAssertTrue(backend.isVoiceProcessingEnabled)
        XCTAssertFalse(backend.isVoiceProcessingBypassed)
        XCTAssertEqual(session.tapFormat.sampleRate, 48_000)
        XCTAssertEqual(session.tapFormat.channelCount, 1)
        XCTAssertEqual(backend.steps, [
            .setVoiceProcessing(true),
            .setVoiceProcessingBypassed(false),
            .configureMinimalOtherAudioDucking,
            .inputOutputFormat,
            .installInputTap(sampleRate: 48_000, channels: 1),
            .prepare,
            .start,
        ])
    }

    func testStandardCaptureDoesNotEnableVoiceProcessingOrDucking() throws {
        let backend = FakeAudioCaptureBackend(
            preVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        )
        let session = try CTOVoiceAudioCaptureSession.start(
            preferVoiceProcessing: false,
            backendFactory: { backend },
            onBuffer: { _ in }
        ).get()
        defer { session.stop() }

        XCTAssertFalse(session.isVoiceProcessingActive)
        XCTAssertFalse(backend.isVoiceProcessingEnabled)
        XCTAssertEqual(backend.steps, [
            .inputOutputFormat,
            .installInputTap(sampleRate: 44_100, channels: 2),
            .prepare,
            .start,
        ])
    }

    func testFallsBackCleanlyWhenDeviceRejectsVoiceProcessing() throws {
        let failingVPIO = FakeAudioCaptureBackend()
        failingVPIO.voiceProcessingError = FakeAudioCaptureBackend.Failure(message: "VPIO unsupported")
        let fallbackBackend = FakeAudioCaptureBackend(
            preVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        )
        var created = 0
        let result = CTOVoiceAudioCaptureSession.start(
            backendFactory: {
                created += 1
                return created == 1 ? failingVPIO : fallbackBackend
            },
            onBuffer: { _ in }
        )
        let session = try result.get()
        defer { session.stop() }

        XCTAssertEqual(created, 2)
        XCTAssertFalse(session.isVoiceProcessingActive)
        XCTAssertTrue(fallbackBackend.isRunning)
        XCTAssertEqual(session.tapFormat.sampleRate, 44_100)
        XCTAssertEqual(session.tapFormat.channelCount, 2)
        XCTAssertFalse(fallbackBackend.steps.contains(.setVoiceProcessing(true)))
    }

    func testFallsBackCleanlyWhenEngineStartFailsWithVoiceProcessing() throws {
        let failingStart = FakeAudioCaptureBackend()
        failingStart.startError = FakeAudioCaptureBackend.Failure(message: "HAL VPIO start failed")
        let fallbackBackend = FakeAudioCaptureBackend(
            preVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        )
        var created = 0
        let result = CTOVoiceAudioCaptureSession.start(
            backendFactory: {
                created += 1
                return created == 1 ? failingStart : fallbackBackend
            },
            onBuffer: { _ in }
        )
        let session = try result.get()
        defer { session.stop() }

        XCTAssertEqual(created, 2)
        XCTAssertFalse(session.isVoiceProcessingActive)
        XCTAssertTrue(failingStart.steps.contains(.removeInputTap), "Failed VPIO attempt must remove its tap")
        XCTAssertTrue(failingStart.steps.contains(.stop), "Failed VPIO attempt must stop its engine")
        XCTAssertTrue(fallbackBackend.isRunning)
    }

    func testFallsBackWhenPostVPIOFormatIsInvalid() throws {
        let zeroFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 0, channels: 1, interleaved: false)!
        let invalidPostVPIO = FakeAudioCaptureBackend(postVPIOFormat: zeroFormat)
        let fallbackBackend = FakeAudioCaptureBackend(
            preVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        )
        var created = 0
        let result = CTOVoiceAudioCaptureSession.start(
            backendFactory: {
                created += 1
                return created == 1 ? invalidPostVPIO : fallbackBackend
            },
            onBuffer: { _ in }
        )
        let session = try result.get()
        defer { session.stop() }

        XCTAssertEqual(created, 2)
        XCTAssertFalse(session.isVoiceProcessingActive)
        XCTAssertEqual(session.tapFormat.sampleRate, 48_000)
    }

    func testReportsErrorWhenBothVPIOAndFallbackFail() {
        let result = CTOVoiceAudioCaptureSession.start(
            backendFactory: {
                let backend = FakeAudioCaptureBackend()
                backend.startError = FakeAudioCaptureBackend.Failure(message: "Device busy")
                return backend
            },
            onBuffer: { _ in }
        )
        switch result {
        case .success:
            XCTFail("Expected start failure")
        case .failure(let error):
            XCTAssertEqual(error, .engineStartFailed("Device busy"))
        }
    }

    func testAudioConversionHandlesMonoStereoDynamicSampleRateAndRMS() throws {
        let backend = FakeAudioCaptureBackend(
            postVPIOFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        )
        let session = try CTOVoiceAudioCaptureSession.start(backendFactory: { backend }, onBuffer: { _ in }).get()
        defer { session.stop() }

        // 48 kHz mono -> 16 kHz mono Int16 (960 frames -> ~320 samples)
        let mono48 = makeFloatBuffer(sampleRate: 48_000, channels: 1, frames: 960, amplitude: 0.5)
        let monoSamples = try XCTUnwrap(session.convertToPCM16(mono48))
        XCTAssertGreaterThan(monoSamples.count, 250)
        XCTAssertLessThan(monoSamples.count, 400)
        XCTAssertGreaterThan(CTOVoiceAudioCaptureSession.rms(of: mono48), 0.2)

        // Dynamic format change to 44.1 kHz stereo -> converter rebuilds cleanly
        let stereo44 = makeFloatBuffer(sampleRate: 44_100, channels: 2, frames: 882, amplitude: 0.4)
        let stereoSamples = try XCTUnwrap(session.convertToPCM16(stereo44))
        XCTAssertGreaterThan(stereoSamples.count, 250)

        // Int16 buffer RMS support
        let int16Format = CTOLiveTranscriberFactory.inputFormat
        let int16Buffer = AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 320)!
        int16Buffer.frameLength = 320
        for i in 0..<320 {
            int16Buffer.int16ChannelData?[0][i] = 16_384
        }
        XCTAssertEqual(CTOVoiceAudioCaptureSession.rms(of: int16Buffer), 0.5, accuracy: 0.01)
    }

    func testDiscreteMultiChannelVPIOFormatProducesNonSilentPCM16() throws {
        // Real macOS VoiceProcessingIO on Apple Silicon exposes a 9-channel DiscreteInOrder format
        // (and built-in mic arrays expose 3-channel DiscreteInOrder). AVAudioConverter silently
        // outputs all zeros when converting DiscreteInOrder -> mono unless downmixed to mono first.
        for channelCount: UInt32 in [3, 9] {
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channelCount))
            let discreteFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                interleaved: false,
                channelLayout: layout
            )
            let backend = FakeAudioCaptureBackend(postVPIOFormat: discreteFormat)
            let session = try CTOVoiceAudioCaptureSession.start(backendFactory: { backend }, onBuffer: { _ in }).get()
            defer { session.stop() }

            let frames: AVAudioFrameCount = 4_800
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: discreteFormat, frameCapacity: frames))
            buffer.frameLength = frames
            for ch in 0..<Int(channelCount) {
                let ptr = try XCTUnwrap(buffer.floatChannelData?[ch])
                for i in 0..<Int(frames) {
                    ptr[i] = 0.5 * sin(2 * .pi * 440 * Float(i) / 48_000)
                }
            }

            let samples = try XCTUnwrap(session.convertToPCM16(buffer))
            XCTAssertGreaterThan(samples.count, 1_000)
            let peak = samples.map { $0 == Int16.min ? Int16.max : abs($0) }.max() ?? 0
            XCTAssertGreaterThan(
                peak, 10_000,
                "Expected audible PCM16 output for \(channelCount)-ch DiscreteInOrder buffer, got peak \(peak)"
            )
        }
    }

    func testMultiChannelBufferWithSingleActiveChannelPreservesGainAndRMS() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 8))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout
        )
        let backend = FakeAudioCaptureBackend(postVPIOFormat: format)
        let session = try CTOVoiceAudioCaptureSession.start(backendFactory: { backend }, onBuffer: { _ in }).get()
        defer { session.stop() }

        let frames: AVAudioFrameCount = 4_800
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for ch in 0..<8 {
            let ptr = try XCTUnwrap(buffer.floatChannelData?[ch])
            for i in 0..<Int(frames) {
                ptr[i] = ch == 3 ? 0.5 * sin(2 * .pi * 440 * Float(i) / 48_000) : 0
            }
        }

        XCTAssertGreaterThan(CTOVoiceAudioCaptureSession.rms(of: buffer), 0.3)
        let samples = try XCTUnwrap(session.convertToPCM16(buffer))
        let peak = samples.map { $0 == Int16.min ? Int16.max : abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 10_000, "Single active channel must preserve unity gain instead of dividing by 8")
    }

    func testConfigurationChangeDuringVPIOSetupDoesNotLoopButLaterRouteChangeRestarts() {
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(reviewMode: .immediate)
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .visible
        defer { tab.engine.stop() }

        var backends: [FakeAudioCaptureBackend] = []
        tab.engine.audioCaptureBackendFactory = {
            let backend = FakeAudioCaptureBackend()
            backend.postConfigChangeDuringSetVoiceProcessing = true
            backends.append(backend)
            return backend
        }

        // Idle startup uses standard capture without VPIO (zero system ducking).
        tab.engine.startAudioCapture()
        settle()
        XCTAssertEqual(backends.count, 1)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)

        // Starting dictation enables VPIO; config change posted during setVoiceProcessingEnabled must not loop.
        tab.press()
        settle()
        XCTAssertEqual(backends.count, 2, "Config change posted during setVoiceProcessingEnabled must not cause a restart loop")
        XCTAssertFalse(backends[0].isRunning)
        XCTAssertTrue(backends[1].isRunning)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)

        // Later hardware route change (e.g. AirPods connected) cleanly restarts capture with VPIO still active.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: backends[1])
        settle()
        XCTAssertEqual(backends.count, 3)
        XCTAssertFalse(backends[1].isRunning)
        XCTAssertTrue(backends[2].isRunning)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)
    }

    func testIdleVoiceModeUsesStandardCaptureAndSwitchesToVPIOOnlyDuringSpeech() {
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(reviewMode: .immediate)
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .visible
        defer { tab.engine.stop() }

        var backends: [FakeAudioCaptureBackend] = []
        tab.engine.audioCaptureBackendFactory = {
            let backend = FakeAudioCaptureBackend()
            backends.append(backend)
            return backend
        }

        // 1. Idle: standard capture, no VPIO, no system ducking.
        tab.engine.startAudioCapture()
        XCTAssertEqual(backends.count, 1)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)
        XCTAssertFalse(backends[0].isVoiceProcessingEnabled)

        // 2. User dictates: switches to VPIO with minimal ducking and stops previous backend.
        tab.press()
        XCTAssertEqual(backends.count, 2)
        XCTAssertFalse(backends[0].isRunning)
        XCTAssertTrue(backends[1].isRunning)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)
        XCTAssertTrue(backends[1].steps.contains(.configureMinimalOtherAudioDucking))

        // 3. Dictation ends -> transcribing / idle: returns to standard capture (zero ducking).
        tab.release()
        settle(0.35)
        XCTAssertEqual(backends.count, 3)
        XCTAssertFalse(backends[1].isRunning)
        XCTAssertTrue(backends[2].isRunning)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)
        tab.transcriptions.first?("Bonjour")
        settle()
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)

        // 4. CTO speaks aloud: enables VPIO to cancel echo for barge-in.
        tab.reply("Réponse du CTO.")
        settle()
        tab.voice.startSound()
        XCTAssertEqual(backends.count, 4)
        XCTAssertFalse(backends[2].isRunning)
        XCTAssertTrue(backends[3].isRunning)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)

        // 5. CTO finishes speaking: immediately returns to standard capture (zero ducking).
        tab.voice.finish()
        settle()
        XCTAssertEqual(backends.count, 5)
        XCTAssertFalse(backends[3].isRunning)
        XCTAssertTrue(backends[4].isRunning)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)

        // 6. Muting while CTO speaks drops VPIO immediately.
        tab.reply("Deuxième réponse.")
        settle()
        tab.voice.startSound()
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)
        tab.engine.toggleMute()
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)
        XCTAssertTrue(backends.last?.isRunning == true)
    }

    func testDeviceWithoutVPIODoesNotRestartInALoopDuringSpeechLifecycle() {
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(reviewMode: .immediate)
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .visible
        defer { tab.engine.stop() }

        var backends: [FakeAudioCaptureBackend] = []
        tab.engine.audioCaptureBackendFactory = {
            let backend = FakeAudioCaptureBackend()
            backend.voiceProcessingError = FakeAudioCaptureBackend.Failure(message: "Unsupported device")
            backends.append(backend)
            return backend
        }

        tab.engine.startAudioCapture()
        XCTAssertEqual(backends.count, 1)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)

        // Starting dictation tries VPIO once (fails) + falls back to standard capture (+2 backends).
        tab.press()
        let countAfterPress = backends.count
        XCTAssertEqual(countAfterPress, 3)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive)
        XCTAssertTrue(backends.last?.isRunning == true)

        // Releasing dictation sees capture is already standard: no extra engine restart needed.
        tab.release()
        settle(0.35)
        XCTAssertEqual(backends.count, countAfterPress, "Returning to idle from a VPIO fallback must not unnecessarily restart standard capture")
        XCTAssertTrue(backends.last?.isRunning == true)
    }

    // MARK: - Recording & TTS Lifecycle

    func testPushToTalkImmediatelyStopsTTSAndKeepsItSilentUntilTranscriptionFinishes() {
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(reviewMode: .immediate)
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .visible
        defer { tab.engine.stop() }

        tab.engine.audioCaptureBackendFactory = { FakeAudioCaptureBackend() }
        tab.engine.startAudioCapture()
        XCTAssertFalse(tab.engine.isVoiceProcessingActive, "Idle mode must not engage VPIO ducking")

        // CTO starts speaking TTS -> VPIO engages.
        tab.reply("Première réponse du CTO.")
        settle()
        tab.voice.startSound()
        XCTAssertTrue(tab.voice.isPlaying)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)

        // User starts Push-to-Talk: TTS must stop synchronously before recording captures voice.
        tab.press()
        XCTAssertFalse(tab.voice.isPlaying, "TTS must stop immediately when Push-to-Talk recording starts")
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)

        // New replies arriving during recording must wait and not play into the microphone.
        tab.reply("Réponse pendant la dictée.")
        settle()
        XCTAssertFalse(tab.voice.isPlaying)
        XCTAssertEqual(tab.voice.asked, ["Première réponse du CTO."])

        tab.release()
        settle(0.35)
        XCTAssertEqual(tab.transcriptions.count, 1)
        XCTAssertEqual(tab.voice.asked, ["Première réponse du CTO."], "TTS remains suspended during transcription")
        XCTAssertFalse(tab.engine.isVoiceProcessingActive, "VPIO turns off as soon as recording ends")

        tab.transcriptions[0]("Nouvelle consigne")
        settle()
        XCTAssertEqual(tab.sent, ["Nouvelle consigne"])
        XCTAssertEqual(tab.voice.asked, ["Première réponse du CTO.", "Réponse pendant la dictée."])
    }

    func testHandsFreeBargeInStopsTTSImmediatelyAndSuspendsFurtherTTSUntilDone() {
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let handsFree = CTOVoicePreferences(triggerMode: .handsFreeVAD, reviewMode: .immediate, silenceDuration: 0.1)
        let tab = FakeVoiceTab(handsFree, floor: floor, router: router)
        tab.visibility = .visible
        defer { tab.engine.stop() }

        var activeBackend: FakeAudioCaptureBackend?
        tab.engine.audioCaptureBackendFactory = {
            let backend = FakeAudioCaptureBackend()
            activeBackend = backend
            return backend
        }
        tab.engine.startAudioCapture()
        XCTAssertFalse(tab.engine.isVoiceProcessingActive, "Hands-free idle must not duck other apps")

        // CTO is speaking aloud -> VPIO activates for echo cancellation.
        tab.reply("Lecture vocale en cours.")
        settle()
        tab.voice.startSound()
        XCTAssertTrue(tab.voice.isPlaying)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)

        // Feed a quiet echo baseline past `CTOBargeInDetector.settlingDuration` (0.6 s),
        // then loud user speech to trigger hands-free barge-in.
        let quietBuffer = makeFloatBuffer(sampleRate: 48_000, channels: 1, frames: 960, amplitude: 0.005)
        for _ in 0..<14 {
            activeBackend?.tapHandler?(quietBuffer)
            tab.engine.handleVADProbability(0.1)
            settle(0.05)
        }
        XCTAssertTrue(tab.voice.isPlaying, "Low-level echo must not interrupt TTS")

        let userSpeechBuffer = makeFloatBuffer(sampleRate: 48_000, channels: 1, frames: 960, amplitude: 0.25)
        for _ in 0..<12 {
            activeBackend?.tapHandler?(userSpeechBuffer)
            tab.engine.handleVADProbability(0.95)
            settle(0.05)
            if !tab.voice.isPlaying { break }
        }

        XCTAssertFalse(tab.voice.isPlaying, "Hands-free speech start must cut CTO TTS immediately")
        XCTAssertEqual(tab.engine.phase, .userSpeaking)
        XCTAssertTrue(tab.engine.isVoiceProcessingActive)

        // Additional replies while the user is speaking must stay queued.
        tab.reply("Réponse en attente.")
        settle()
        XCTAssertEqual(tab.voice.asked, ["Lecture vocale en cours."])

        // Continue speaking past `minimumSpeechDuration` (0.25 s), then pause to finish the utterance.
        settle(0.3)
        tab.engine.handleVADProbability(0.95)
        settle(0.15)
        tab.engine.handleVADProbability(0.05)
        settle()
        XCTAssertEqual(tab.transcriptions.count, 1)
        XCTAssertFalse(tab.engine.isVoiceProcessingActive, "VPIO turns off once hands-free utterance ends")
        tab.transcriptions.first?("Stoppe le serveur")
        settle()
        XCTAssertEqual(tab.sent, ["Stoppe le serveur"])
        XCTAssertEqual(tab.voice.asked, ["Lecture vocale en cours.", "Réponse en attente."])
    }
}

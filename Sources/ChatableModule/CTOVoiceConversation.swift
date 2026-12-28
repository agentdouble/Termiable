import AppKit
import AVFoundation
import Foundation
import AppUI
import Speech

/// Coordinates the spoken conversation of a CTO tab: microphone, dictation, review of the draft, spoken reply.
/// Everything runs on the main queue except the audio tap and the voice detector, which share `lock`.
public final class CTOVoiceEngine: @unchecked Sendable {
    public var onPhaseChanged: ((CTOVoicePhase) -> Void)?
    public var onLiveTranscriptChanged: ((String) -> Void)?
    public var onAudioLevelChanged: ((Float) -> Void)?
    public var onSpeechLevelChanged: ((Float) -> Void)?
    public var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)?
    public var onUtteranceReady: ((String) -> Void)?
    /// Fired when a finalized utterance is ready for optional user editing (in `.autoGrace` or `.manual` review mode).
    public var onDraftReadyForReview: ((String, CTOVoiceReviewMode) -> Void)?
    /// Project names, worker names and SSH machines, to recognize them inside French sentences.
    public var dynamicVocabularyTerms: [String] = []

    public private(set) var preferences: CTOVoicePreferences
    public private(set) var phase: CTOVoicePhase = .off {
        didSet {
            guard oldValue != phase else { return }
            DispatchQueue.main.async { [weak self, phase] in self?.onPhaseChanged?(phase) }
        }
    }
    public private(set) var capabilities = CTOVoiceCapabilities(appleSpeechAvailable: CTOVoiceDaemonClient.isAppleSpeechSupported())
    public private(set) var isMuted = false
    public private(set) var isCTOThinking = false
    private var gesture: CTOPushToTalkGesture
    /// Temporarily pauses Push-to-Talk hotkey handling while the user types or binds a new key.
    public var isSuspendingHotkeys = false

    /// The dictated text is on screen and leaves by itself in a moment: its answer comes first, not another voice.
    public var isDraftAboutToBeSent = false {
        didSet {
            draftDeadline = ProcessInfo.processInfo.systemUptime + Self.maximumDraftCountdown
            holdSpeechWhileDictating()
        }
    }

    /// A dictated text is on screen, waiting for the user or for its automatic sending.
    public var hasDraftInReview = false { didSet { reportActivity() } }
    /// Tells whether the tab is in front of the user when a dictation starts.
    public var tabVisibility: (() -> CTOTabVisibility)?
    /// Whether this tab's overlay is the one to show.
    public private(set) var isOnStage = true
    public var onStageChanged: ((Bool) -> Void)?
    /// The voice settings were changed from another tab.
    public var onPreferencesAdopted: (() -> Void)?

    /// One sentence spoken by the user, with its own recognizer. Its audio and text never outlive it.
    private final class Utterance {
        var samples: [Int16]
        var transcriber: CTOLiveTranscriber?
        var maximumSamples = CTOVoiceEngine.maxUtteranceSamples
        let startedAt = ProcessInfo.processInfo.systemUptime

        /// Nothing more is recorded after that.
        var deadline: TimeInterval { startedAt + Double(maximumSamples) / Double(CTOVoiceEngine.sampleRate) }

        init(samples: [Int16]) { self.samples = samples }
    }

    private static let sampleRate = 16_000
    private static let maxPreRollSamples = sampleRate / 3
    private static let maxUtteranceSamples = sampleRate * 120
    /// Hands-free dictations last longer than what one holds a key for.
    private static let maxLockedSamples = sampleRate * 600
    /// Fingers leave the key slightly before the voice stops.
    private static let releaseTail: TimeInterval = 0.25

    private static let silenceBeforeTakingOver: TimeInterval = 0.5

    private let daemon: CTOVoiceDaemonClient
    private static let maximumDraftCountdown: TimeInterval = 10
    /// A transcription that takes longer than that, plus a share of the recording, will not come back.
    private static let maximumTranscriptionDelay: TimeInterval = 60

    private let speechOutput: CTOSpeechOutput
    private let speechFloor: CTOSpeechFloor
    private let dictationRouter: CTODictationRouter
    private let speakerID = UUID()
    private let previewID = UUID()
    /// Reply being written, or the last one.
    private var replyID = UUID()
    private var speechFeed = CTOSpeechFeed()
    private var daemonRestarts = 0

    private var audioEngine: AVAudioEngine?
    private var audioConverter: AVAudioConverter?
    private var configurationObserver: NSObjectProtocol?
    private var appleSpeechAuthorized = false
    private var smoothedLevel: Float = 0
    private var smoothedSpeechLevel: Float = 0

    private let lock = NSLock()
    private var vadMachine: CTOVADStateMachine
    private var vadChunkAccumulator = Data()
    private var preRoll: [Int16] = []
    private var recording: Utterance?
    private var isAssistantSpeaking = false
    /// A CTO tab, maybe another one, is being read aloud.
    private var isRoomVoiceAudible = false
    /// Set while another tab listens: the end of a sentence begun there must not start one here.
    private var mustHearSilenceFirst = false
    private var quietSince: TimeInterval?
    private var bargeIn = CTOBargeInDetector()
    private var microphoneLevel: Float = 0

    private var transcriptionsInProgress = 0
    private var transcriptionDeadline: TimeInterval = 0
    private var draftDeadline: TimeInterval = 0
    /// Replaces speech recognition in tests.
    var transcriptionForTesting: ((@escaping (String) -> Void) -> Void)?
    /// Changes when the voice mode stops, so results that arrive later are ignored.
    private var session = 0
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?

    public convenience init(preferences: CTOVoicePreferences = CTOVoicePreferences.load()) {
        self.init(preferences: preferences, speechOutput: nil, speechFloor: .shared, dictationRouter: .shared)
    }

    init(
        preferences: CTOVoicePreferences, speechOutput: CTOSpeechOutput?,
        speechFloor: CTOSpeechFloor, dictationRouter: CTODictationRouter
    ) {
        self.preferences = preferences
        let daemon = CTOVoiceDaemonClient()
        self.daemon = daemon
        self.speechOutput = speechOutput ?? CTOSpeechPlayer(daemon: daemon)
        self.speechFloor = speechFloor
        self.dictationRouter = dictationRouter
        gesture = CTOPushToTalkGesture(isDoubleTapEnabled: preferences.doubleTapToLock)
        vadMachine = CTOVADStateMachine(silenceDuration: preferences.silenceDuration)
        daemon.onCapabilitiesChanged = { [weak self] in self?.handleCapabilities($0) }
        daemon.onVADResult = { [weak self] probability, _ in self?.handleVADProbability(probability) }
        self.speechOutput.onAudioLevelChanged = { [weak self] level in
            self?.handleSpeechOutputLevel(level)
        }
    }

    deinit { stop() }

    // MARK: - Lifecycle

    public func start() {
        guard !phase.isActive else { return }
        // The settings may have changed in another tab since this one was last used.
        adopt(CTOVoicePreferences.load())
        activate()
        if daemon.start() { warmUpModels() }
        refreshKeyMonitors()
        requestPermissionsAndStartAudio()
    }

    /// Everything `start` does before touching the devices.
    func activate() {
        session += 1
        isMuted = false
        gesture.reset()
        transcriptionsInProgress = 0
        daemonRestarts = 0
        speechFloor.join(speakerID, output: speechOutput) { [weak self] in self?.handleSpeechFloor($0) }
        phase = .starting("Préparation du micro…")
        dictationRouter.join(speakerID, visibility: { [weak self] in self?.tabVisibility?() ?? .hidden }) { [weak self] event in
            self?.handleDictationRouter(event)
        }
    }

    private func handleDictationRouter(_ event: CTODictationRouter.Event) {
        switch event {
        case .stage(let isOnStage):
            self.isOnStage = isOnStage
            onStageChanged?(isOnStage)
        case .preferences(let updated):
            adopt(updated)
            onPreferencesAdopted?()
        }
    }

    public func stop() {
        session += 1
        removeKeyMonitors()
        speechFeed.silence()
        speechFloor.leave(speakerID)
        stopAudioCapture()
        discardRecording()
        dictationRouter.leave(speakerID)
        daemon.stop()
        lock.withLock {
            vadMachine.reset()
            preRoll.removeAll()
            vadChunkAccumulator.removeAll()
            isAssistantSpeaking = false
            isRoomVoiceAudible = false
            mustHearSilenceFirst = false
        }
        gesture.reset()
        isMuted = false
        isCTOThinking = false
        transcriptionsInProgress = 0
        smoothedSpeechLevel = 0
        phase = .off
        DispatchQueue.main.async { [weak self] in
            self?.onLiveTranscriptChanged?("")
            self?.onAudioLevelChanged?(0)
            self?.onSpeechLevelChanged?(0)
        }
    }

    public func updatePreferences(_ updated: CTOVoicePreferences) {
        updated.save()
        adopt(updated)
        dictationRouter.sharePreferences(updated, from: speakerID)
    }

    /// One key and one way of dictating for all tabs: any of them can be the next to receive a dictation.
    private func adopt(_ updated: CTOVoicePreferences) {
        let previous = preferences
        preferences = updated
        lock.withLock { vadMachine.silenceDuration = updated.silenceDuration }
        gesture.isDoubleTapEnabled = updated.doubleTapToLock
        guard phase.isActive else { return }
        if updated.triggerMode != previous.triggerMode || updated.pushToTalkKey != previous.pushToTalkKey
            || updated.doubleTapToLock != previous.doubleTapToLock {
            gesture.reset()
            discardRecording()
            refreshKeyMonitors()
            refreshIdlePhase()
        }
        if updated.ttsMode != previous.ttsMode { warmUpModels() }
    }

    private func warmUpModels() {
        daemon.warmUp(
            engine: preferences.ttsMode.rawValue,
            voice: preferences.ttsMode == .natural ? preferences.naturalVoice : preferences.kokoroVoice
        )
    }

    private func handleCapabilities(_ updated: CTOVoiceCapabilities) {
        capabilities = updated
        onCapabilitiesChanged?(updated)
        guard phase.isActive else { return }
        if !updated.daemonConnected, daemonRestarts < 2 {
            daemonRestarts += 1
            if daemon.start() { warmUpModels() }
        }
        (speechOutput as? CTOSpeechPlayer)?.pump()
        speechFloor.scheduleUpdate()
    }

    public func toggleMute() {
        guard phase.isActive else { return }
        isMuted.toggle()
        if isMuted {
            gesture.reset()
            discardRecording()
            onLiveTranscriptChanged?("")
        }
        refreshIdlePhase()
    }

    private func refreshIdlePhase() {
        guard phase.isActive else { return }
        holdSpeechWhileDictating()
        reportActivity()
        let isRecording = lock.withLock { recording != nil }
        if isMuted {
            phase = .muted
        } else if gesture.isLocked {
            phase = .dictationLocked
        } else if gesture.isRecording || (isRecording && preferences.triggerMode == .handsFreeVAD) {
            phase = .userSpeaking
        } else if isRecording || transcriptionsInProgress > 0 {
            phase = .transcribing
        } else if isAssistantSpeaking {
            phase = .assistantSpeaking
        } else if isCTOThinking {
            phase = .thinking
        } else if preferences.triggerMode == .pushToTalk {
            phase = .readyToHold(preferences.pushToTalkKey.displayLabel)
        } else {
            phase = .listening
        }
    }

    private func reportActivity() {
        let activity: CTODictationRouter.Activity
        if lock.withLock({ recording != nil }) {
            activity = .recording
        } else if hasDraftInReview {
            activity = .reviewing
        } else if transcriptionsInProgress > 0 {
            activity = .transcribing
        } else {
            activity = isAssistantSpeaking ? .speaking : .idle
        }
        dictationRouter.setActivity(activity, of: speakerID)
    }

    /// No CTO tab speaks from the first word to the transcribed text. Every reason to wait has an end of its own,
    /// so a silent microphone or a lost transcription cannot keep the replies waiting forever.
    private func holdSpeechWhileDictating() {
        guard phase.isActive else { return }
        let deadlines = [
            lock.withLock { recording?.deadline },
            transcriptionsInProgress > 0 ? transcriptionDeadline : nil,
            isDraftAboutToBeSent ? draftDeadline : nil,
        ]
        speechFloor.hold(until: deadlines.compactMap { $0 }.max(), by: speakerID)
    }

    // MARK: - CTO replies

    /// Call with `true` when CTO starts a reply, `false` when it is over.
    public func setCTOThinking(_ thinking: Bool) {
        isCTOThinking = thinking
        if thinking {
            replyID = UUID()
            speechFeed.reset()
        }
        refreshIdlePhase()
    }

    /// Speaks the sentences of the reply as soon as each one is complete, or once the user has finished dictating.
    public func speakAssistantReply(_ markdown: String, isComplete: Bool) {
        guard phase.isActive else { return }
        speechFloor.say(
            speechFeed.sentences(in: markdown, isComplete: isComplete),
            reply: replyID, member: speakerID, preferences: preferences
        )
    }

    /// Silences this tab, including what it had left to say.
    public func interruptAssistantSpeech() {
        if speechFloor.interrupt(member: speakerID).contains(replyID) { speechFeed.silence() }
        refreshIdlePhase()
    }

    /// The reply being written was cancelled; earlier ones are still worth hearing.
    public func cancelCurrentReply() {
        speechFeed.silence()
        speechFloor.drop(reply: replyID)
        refreshIdlePhase()
    }

    /// Lets the user hear the voice selected in the settings.
    public func previewVoice() {
        guard phase.isActive else { return }
        speechFloor.sayFirst(
            "Bonjour, c'est avec cette voix que je te répondrai.",
            reply: previewID, member: speakerID, preferences: preferences
        )
    }

    private func handleSpeechFloor(_ event: CTOSpeechFloor.Event) {
        switch event {
        case .speaking(let speaking):
            lock.withLock { isAssistantSpeaking = speaking }
            if !speaking {
                smoothedSpeechLevel = 0
                onSpeechLevelChanged?(0)
            }
            refreshIdlePhase()
        case .roomVoice(let audible):
            handleRoomVoiceChanged(audible)
        case .cut(let reply):
            if reply == replyID { speechFeed.silence() }
        }
    }

    private func handleSpeechOutputLevel(_ rawLevel: Float) {
        let clamped = max(0, min(1, rawLevel))
        let isSpeaking = lock.withLock { isAssistantSpeaking }
        guard isSpeaking else {
            if smoothedSpeechLevel > 0 {
                smoothedSpeechLevel = 0
                onSpeechLevelChanged?(0)
            }
            return
        }
        // Snappy attack so syllables pop immediately, gentler release for liquid motion.
        let alpha: Float = clamped >= smoothedSpeechLevel ? 0.6 : 0.35
        smoothedSpeechLevel = smoothedSpeechLevel * (1 - alpha) + clamped * alpha
        onSpeechLevelChanged?(smoothedSpeechLevel)
    }

    private func handleRoomVoiceChanged(_ audible: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let isRecording = lock.withLock { () -> Bool in
            isRoomVoiceAudible = audible
            if audible { bargeIn.readingStarted(at: now) }
            // The user is the one speaking: keep listening to them.
            guard recording == nil else { return true }
            if audible {
                vadMachine.reset()
            } else {
                vadMachine.noteAssistantStoppedSpeaking(at: now)
                preRoll.removeAll(keepingCapacity: true)
            }
            return false
        }
        if !isRecording { daemon.resetVAD() }
    }

    // MARK: - Push-to-Talk

    /// Returns whether the press is meant for this tab, even when it cannot record.
    @discardableResult
    func pressPushToTalk(at time: TimeInterval) -> Bool {
        guard dictationRouter.recipient(forPressAt: time) == speakerID || gesture.isRecording else { return false }
        if !gesture.isRecording {
            guard phase.isActive, !isMuted else { return true }
            if case .error = phase { return true }
        }
        perform(gesture.press(at: time))
        return true
    }

    func releasePushToTalk(at time: TimeInterval) { perform(gesture.release(at: time)) }

    private func perform(_ actions: [CTOPushToTalkGesture.Action]) {
        for action in actions {
            switch action {
            case .start: startDictation()
            case .lock:
                lock.withLock { recording?.maximumSamples = Self.maxLockedSamples }
                refreshIdlePhase()
            case .send(let withTail): sendDictation(withTail: withTail)
            case .discard:
                discardRecording()
                onLiveTranscriptChanged?("")
                refreshIdlePhase()
            }
        }
        scheduleGestureExpiry()
    }

    private func scheduleGestureExpiry() {
        guard let deadline = gesture.deadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // One more turn of the run loop: a second tap already queued behind a busy main thread goes first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                guard let self, self.gesture.deadline == deadline else { return }
                self.perform(self.gesture.expire(at: ProcessInfo.processInfo.systemUptime))
            }
        }
    }

    private func startDictation() {
        // Pressed again before the end of the previous tail: that sentence is complete.
        finishRecording()
        // The voice stops before the recording starts, so that it is not part of it.
        speechFloor.hold(until: ProcessInfo.processInfo.systemUptime + Self.releaseTail, by: speakerID)
        guard lock.withLock({ startRecordingLocked() }) else {
            gesture.reset()
            return refreshIdlePhase()
        }
        attachTranscriber()
        onLiveTranscriptChanged?("")
        refreshIdlePhase()
    }

    private func sendDictation(withTail: Bool) {
        guard withTail else { return finishRecording() }
        let current = lock.withLock { recording }
        refreshIdlePhase()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseTail) { [weak self] in
            guard let self, let current, self.lock.withLock({ self.recording === current }) else { return }
            self.finishRecording()
        }
    }

    private func refreshKeyMonitors() {
        removeKeyMonitors()
        guard phase.isActive, preferences.triggerMode == .pushToTalk else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handlePushToTalkKeyEvent(event) == true ? nil : event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handlePushToTalkKeyEvent(event)
        }
    }

    private func removeKeyMonitors() {
        for monitor in [localKeyMonitor, globalKeyMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
        localKeyMonitor = nil
        globalKeyMonitor = nil
    }

    /// Returns whether the event belongs to the voice mode and must not reach the focused view.
    @discardableResult
    private func handlePushToTalkKeyEvent(_ event: NSEvent) -> Bool {
        guard phase.isActive, preferences.triggerMode == .pushToTalk, !isSuspendingHotkeys else { return false }
        // The user is correcting a draft, maybe the one of another tab: keys are for typing.
        if NSApp.keyWindow is CTOVoiceFloatingPanel, !gesture.isRecording { return false }
        let binding = preferences.pushToTalkKey
        switch event.type {
        case .flagsChanged:
            switch binding.transitionForFlagsChanged(keyCode: event.keyCode, flags: event.modifierFlags) {
            case .pressed: pressPushToTalk(at: event.timestamp)
            case .released: releasePushToTalk(at: event.timestamp)
            case .none: break
            }
            return false // never swallow modifiers
        case .keyDown:
            if event.keyCode == 53, gesture.isHolding {
                perform(gesture.interruptPress())
                return true
            }
            if binding.matchesKeyDown(keyCode: event.keyCode, flags: event.modifierFlags, isRepeat: event.isARepeat) {
                return pressPushToTalk(at: event.timestamp)
            }
            if binding.isModifierOnly {
                // The modifier is being used for a shortcut or a special character, not to speak.
                perform(gesture.interruptPress())
                return false
            }
            return gesture.isKeyDown && event.keyCode == binding.keyCode
        case .keyUp:
            guard binding.matchesKeyUp(keyCode: event.keyCode), gesture.isKeyDown else { return false }
            releasePushToTalk(at: event.timestamp)
            return true
        default:
            return false
        }
    }

    // MARK: - Utterances

    /// Fails when another tab is the one listening.
    private func startRecordingLocked() -> Bool {
        guard dictationRouter.begin(by: speakerID) else { return false }
        recording = Utterance(samples: preRoll)
        preRoll.removeAll(keepingCapacity: true)
        return true
    }

    /// Gives the current utterance a recognizer of its own, starting with the audio already captured.
    private func attachTranscriber() {
        guard appleSpeechAuthorized, let target = lock.withLock({ recording }), target.transcriber == nil else { return }
        let terms = CTOVoiceVocabulary.mergedTerms(dynamicTerms: dynamicVocabularyTerms, customCSV: preferences.customVocabulary)
        guard let transcriber = CTOLiveTranscriberFactory.make(
            localeIdentifier: preferences.localeIdentifier, contextualTerms: terms
        ) else { return }
        transcriber.onPartialText = { [weak self, weak target] text in
            guard let self, let target, self.lock.withLock({ self.recording === target }) else { return }
            self.onLiveTranscriptChanged?(text)
        }
        lock.withLock {
            transcriber.append(target.samples)
            target.transcriber = transcriber
        }
    }

    private func takeRecording() -> Utterance? {
        lock.withLock {
            guard let taken = recording else { return nil }
            recording = nil
            dictationRouter.end(by: speakerID)
            return taken
        }
    }

    private func discardRecording() {
        takeRecording()?.transcriber?.cancel()
    }

    private func finishRecording() {
        guard let utterance = takeRecording() else { return }
        utterance.transcriber?.onPartialText = nil
        transcriptionsInProgress += 1
        transcriptionDeadline = ProcessInfo.processInfo.systemUptime + Self.maximumTranscriptionDelay
            + Double(utterance.samples.count / Self.sampleRate) / 5
        refreshIdlePhase()
        let current = session
        transcribe(utterance) { [weak self] text in
            guard let self, self.session == current else { return }
            self.transcriptionsInProgress -= 1
            self.deliver(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Whisper reads the whole sentence again for accuracy; Apple's text is used when chosen, or if Whisper fails.
    private func transcribe(_ utterance: Utterance, completion: @escaping @Sendable (String) -> Void) {
        if let transcriptionForTesting { return transcriptionForTesting(completion) }
        let apple = utterance.transcriber
        let useApple: @Sendable () -> Void = {
            if let apple { apple.finish(completion) } else { DispatchQueue.main.async { completion("") } }
        }
        let whisperReady = daemon.isStarting || daemon.capabilities.whisperTurbo
        guard whisperReady, utterance.samples.count >= Self.sampleRate / 5 else { return useApple() }
        if preferences.sttMode == .appleSpeechAnalyzer, let apple {
            apple.finish { [weak self] text in
                guard text.isEmpty, let self else { return completion(text) }
                self.transcribeWithWhisper(utterance.samples) { completion($0 ?? "") }
            }
            return
        }
        transcribeWithWhisper(utterance.samples) { text in
            if let text, !text.isEmpty {
                apple?.cancel()
                completion(text)
            } else {
                useApple()
            }
        }
    }

    private func transcribeWithWhisper(_ samples: [Int16], completion: @escaping @Sendable (String?) -> Void) {
        let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent("cto-stt-\(UUID().uuidString).wav")
        guard (try? CTOVoiceWAVWriter.writePCM16Mono(samples, sampleRate: Self.sampleRate, to: wavURL)) != nil else {
            return completion(nil)
        }
        let language = preferences.isFrench ? "fr" : "en"
        let prompt = CTOVoiceVocabulary.whisperInitialPrompt(
            language: language, dynamicTerms: dynamicVocabularyTerms, customCSV: preferences.customVocabulary
        )
        daemon.transcribe(wavURL: wavURL, language: language, initialPrompt: prompt) { result in
            try? FileManager.default.removeItem(at: wavURL)
            DispatchQueue.main.async { completion(try? result.get()) }
        }
    }

    private func deliver(_ text: String) {
        refreshIdlePhase()
        guard phase.isActive, !isMuted, !text.isEmpty else {
            if !gesture.isRecording { onLiveTranscriptChanged?("") }
            return
        }
        // Already speaking again: the previous sentence cannot be reviewed any more, so it goes as it would have.
        let isRecordingAgain = lock.withLock { recording != nil }
        if preferences.reviewMode == .immediate || (isRecordingAgain && preferences.reviewMode == .autoGrace) {
            if !isRecordingAgain { onLiveTranscriptChanged?("") }
            onUtteranceReady?(text)
        } else if let onDraftReadyForReview {
            onLiveTranscriptChanged?(text)
            onDraftReadyForReview(text, preferences.reviewMode)
        } else {
            onUtteranceReady?(text)
        }
    }

    // MARK: - Hands-free detection

    func handleVADProbability(_ probability: Float) {
        guard preferences.triggerMode == .handsFreeVAD else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let (event, isStale) = lock.withLock { () -> (CTOVADEvent?, Bool) in
            guard recording != nil || isListening(probability: probability, at: now) else {
                vadMachine.reset()
                return (nil, false)
            }
            if recording == nil, isRoomVoiceAudible, !isMuted,
               bargeIn.process(probability: probability, level: microphoneLevel, at: now) {
                guard startRecordingLocked() else { return (nil, false) }
                vadMachine.beginSpeech(at: now)
                return (.speechStarted, false)
            }
            // A reply that starts meanwhile must not throw away the sentence being dictated.
            let gated = isMuted || (recording == nil && (isRoomVoiceAudible || isCTOThinking))
            let event = vadMachine.process(probability: probability, at: now, gated: gated)
            if event == .speechStarted, !startRecordingLocked() {
                vadMachine.reset()
                return (nil, false)
            }
            // A cough is not a sentence: the detector went back to silence without an event.
            return (event, event == nil && recording != nil && !vadMachine.isSpeechActive)
        }
        if case .speechEnded = event { daemon.resetVAD() }
        guard event != nil || isStale else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.phase.isActive, self.preferences.triggerMode == .handsFreeVAD else { return }
            switch event {
            case .speechStarted:
                self.attachTranscriber()
                self.onLiveTranscriptChanged?("")
                self.refreshIdlePhase()
            case .speechEnded:
                self.finishRecording()
            case nil:
                guard self.lock.withLock({ self.recording != nil && !self.vadMachine.isSpeechActive }) else { return }
                self.discardRecording()
                self.onLiveTranscriptChanged?("")
                self.refreshIdlePhase()
            }
        }
    }

    /// Whether hands-free speech is for this tab. One that takes over first waits for the current sentence to end.
    private func isListening(probability: Float, at now: TimeInterval) -> Bool {
        guard dictationRouter.isRecipient(speakerID) else {
            mustHearSilenceFirst = true
            quietSince = nil
            return false
        }
        guard mustHearSilenceFirst else { return true }
        guard probability < vadMachine.speechThreshold else {
            quietSince = nil
            return false
        }
        let since = quietSince ?? now
        quietSince = since
        mustHearSilenceFirst = now - since < Self.silenceBeforeTakingOver
        return !mustHearSilenceFirst
    }

    // MARK: - Microphone

    private func requestPermissionsAndStartAudio() {
        let current = session
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.session == current else { return }
                guard granted else {
                    self.phase = .error("Accès au microphone refusé dans Réglages Système.")
                    return
                }
                SFSpeechRecognizer.requestAuthorization { [weak self] status in
                    DispatchQueue.main.async {
                        guard let self, self.session == current else { return }
                        self.appleSpeechAuthorized = status == .authorized
                        self.startAudioCapture()
                    }
                }
            }
        }
    }

    private func startAudioCapture() {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardwareFormat = input.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            failMicrophone("Aucun microphone actif détecté.")
            return
        }
        audioConverter = AVAudioConverter(from: hardwareFormat, to: CTOLiveTranscriberFactory.inputFormat)
        audioEngine = engine
        input.installTap(onBus: 0, bufferSize: 1024, format: hardwareFormat) { [weak self] buffer, _ in
            self?.processIncomingAudio(buffer)
        }
        // Changing the microphone (headphones, AirPods) stops the engine silently.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.phase.isActive else { return }
            self.stopAudioCapture()
            self.startAudioCapture()
        }
        do {
            engine.prepare()
            try engine.start()
            if case .error = phase { phase = .starting("Préparation du micro…") }
            refreshIdlePhase()
        } catch {
            stopAudioCapture()
            failMicrophone("Impossible de démarrer le micro : \(error.localizedDescription)")
        }
    }

    /// Nothing more can be recorded: what was said before is transcribed, and the dictation is over.
    func failMicrophone(_ message: String) {
        gesture.reset()
        finishRecording()
        phase = .error(message)
    }

    private func stopAudioCapture() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        audioConverter = nil
    }

    private func processIncomingAudio(_ buffer: AVAudioPCMBuffer) {
        let rms = Self.rms(of: buffer)
        smoothedLevel = smoothedLevel * 0.65 + min(1, rms * 8) * 0.35
        let level = smoothedLevel
        DispatchQueue.main.async { [weak self] in self?.onAudioLevelChanged?(level) }

        guard let samples = convertToPCM16(buffer), !samples.isEmpty else { return }
        lock.withLock {
            microphoneLevel = rms
            if let recording {
                if recording.samples.count < recording.maximumSamples {
                    recording.samples.append(contentsOf: samples)
                    recording.transcriber?.append(samples)
                }
            } else {
                preRoll.append(contentsOf: samples)
                preRoll.removeFirst(max(0, preRoll.count - Self.maxPreRollSamples))
            }
        }

        guard preferences.triggerMode == .handsFreeVAD else { return }
        guard daemon.capabilities.sileroVAD else {
            handleVADProbability(rms > 0.018 ? 0.85 : 0.05)
            return
        }
        let (chunk, threshold) = lock.withLock { () -> (Data?, Float) in
            samples.withUnsafeBytes { vadChunkAccumulator.append(contentsOf: $0) }
            guard vadChunkAccumulator.count >= 2048 else { return (nil, 0) } // two 32 ms frames
            defer { vadChunkAccumulator.removeAll(keepingCapacity: true) }
            return (vadChunkAccumulator, vadMachine.speechThreshold)
        }
        if let chunk { daemon.sendVADChunk(chunk, threshold: threshold) }
    }

    private static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }

    private func convertToPCM16(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        guard let converter = audioConverter else { return nil }
        let format = CTOLiveTranscriberFactory.inputFormat
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            outStatus.pointee = consumed ? .noDataNow : .haveData
            defer { consumed = true }
            return consumed ? nil : input
        }
        guard status != .error, output.frameLength > 0, let data = output.int16ChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }

    // MARK: - Installation

    /// Runs the bundled `setup_voice_env.sh` so any Mac can install the local models in one click.
    public func installLocalRuntime(onProgress: @escaping @Sendable (String) -> Void, onComplete: @escaping @Sendable (Bool, String) -> Void) {
        guard let script = CTOVoiceDaemonClient.locateSetupScript() else {
            onComplete(false, "Script d’installation introuvable dans le bundle.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (ok, lastLine) = Self.runInstaller(script, onProgress: onProgress)
            DispatchQueue.main.async {
                if ok, let self, self.phase.isActive {
                    self.speechFloor.yieldFloor(ifHeldBy: self.speakerID)
                    self.daemon.stop()
                    if self.daemon.start() { self.warmUpModels() }
                }
                onComplete(ok, ok ? "Moteur vocal local prêt." : (lastLine.isEmpty ? "Installation échouée." : lastLine))
            }
        }
    }

    private static func runInstaller(_ script: URL, onProgress: @escaping @Sendable (String) -> Void) -> (Bool, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        var environment = ProcessInfo.processInfo.environment
        let paths = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
                     "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", environment["PATH"] ?? ""]
        environment["PATH"] = paths.joined(separator: ":")
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch { return (false, error.localizedDescription) }
        try? output.fileHandleForWriting.close()
        final class LastLine: @unchecked Sendable { var text = "" }
        let lastLine = LastLine()
        let reader = StreamingPipeReader(pipe: output, label: "com.agentdouble.termia.cto.voice.setup") { data in
            for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                lastLine.text = trimmed
                DispatchQueue.main.async { onProgress(trimmed) }
            }
        }
        process.waitUntilExit()
        reader.finish(timeout: 2.0)
        return (process.terminationStatus == 0, lastLine.text)
    }
}

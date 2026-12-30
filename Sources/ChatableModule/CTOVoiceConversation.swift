import AppKit
import AVFoundation
import Foundation
import AppUI
import Speech

/// Coordinates the spoken conversation of a CTO tab: microphone, dictation, review of the draft, spoken reply.
/// Everything runs on the main queue except the audio tap and the voice detector, which share `lock`.
public final class CTOVoiceEngine: @unchecked Sendable {
    public var onPhaseChanged: ((CTOVoicePhase) -> Void)?
    public var onDictationIntentChanged: ((CTOVoiceDictationIntent) -> Void)?
    public var onLiveTranscriptChanged: ((String) -> Void)?
    public var onAudioLevelChanged: ((Float) -> Void)?
    public var onSpeechLevelChanged: ((Float) -> Void)?
    public var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)?
    public var onUtteranceReady: ((String) -> Void)?
    /// Fired when a finalized utterance is ready for optional user editing (in `.autoGrace` or `.manual` review mode).
    public var onDraftReadyForReview: ((String, CTOVoiceReviewMode) -> Void)?
    /// Intent-aware review callback used by CTO views to display a Goal badge while editing the draft.
    public var onIntentDraftReadyForReview: ((String, CTOVoiceReviewMode, CTOVoiceDictationIntent) -> Void)?
    /// Fired when the user explicitly cancels an active recording, in-flight transcription, or pending draft (e.g. via Escape).
    public var onDictationCancelled: (() -> Void)?
    /// Project names, worker names and SSH machines, to recognize them inside French sentences.
    public var dynamicVocabularyTerms: [String] = []

    public private(set) var preferences: CTOVoicePreferences
    public private(set) var phase: CTOVoicePhase = .off {
        didSet {
            guard oldValue != phase else { return }
            DispatchQueue.main.async { [weak self, phase] in self?.onPhaseChanged?(phase) }
        }
    }
    public private(set) var activeDictationIntent: CTOVoiceDictationIntent = .standard {
        didSet {
            guard oldValue != activeDictationIntent else { return }
            DispatchQueue.main.async { [weak self, activeDictationIntent] in
                self?.onDictationIntentChanged?(activeDictationIntent)
            }
        }
    }
    public private(set) var capabilities = CTOVoiceCapabilities(appleSpeechAvailable: CTOVoiceDaemonClient.isAppleSpeechSupported())
    public private(set) var isMuted = false
    public private(set) var isCTOThinking = false
    private var gesture: CTOPushToTalkGesture
    /// Intent of the currently active Push-to-Talk gesture (standard vs Goal shortcut).
    private var activeGestureIntent: CTOVoiceDictationIntent?
    /// Intent to use for the next recording started by `perform(.start)`.
    private var pendingGestureIntent: CTOVoiceDictationIntent = .standard
    /// Temporarily pauses Push-to-Talk hotkey handling while the user types or binds a new key.
    public var isSuspendingHotkeys = false

    public static func broadcastPreferences(_ preferences: CTOVoicePreferences) {
        CTODictationRouter.shared.broadcastPreferences(preferences)
    }

    public static func setGlobalHotkeysSuspended(_ suspended: Bool) {
        CTODictationRouter.shared.setHotkeysSuspended(suspended)
    }

    public static func formattedUtterance(_ text: String, intent: CTOVoiceDictationIntent) -> String {
        switch intent {
        case .standard: return text
        case .goal: return CTOGoalCommand.prefixedPrompt(text)
        }
    }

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
        let intent: CTOVoiceDictationIntent
        var transcriber: CTOLiveTranscriber?
        var maximumSamples = CTOVoiceEngine.maxUtteranceSamples
        let startedAt = ProcessInfo.processInfo.systemUptime

        /// Nothing more is recorded after that.
        var deadline: TimeInterval { startedAt + Double(maximumSamples) / Double(CTOVoiceEngine.sampleRate) }

        init(samples: [Int16], intent: CTOVoiceDictationIntent = .standard) {
            self.samples = samples
            self.intent = intent
        }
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

    private var audioCaptureSession: CTOVoiceAudioCaptureSession?
    private var requestedVoiceProcessingMode = false
    private var configurationObserver: NSObjectProtocol?
    private var appleSpeechAuthorized = false
    private var smoothedLevel: Float = 0
    private var smoothedSpeechLevel: Float = 0
    /// Whether macOS Voice Processing (AEC + voice isolation) is active on the current microphone capture.
    public var isVoiceProcessingActive: Bool {
        lock.withLock { audioCaptureSession?.isVoiceProcessingActive ?? false }
    }
    /// VoiceProcessingIO (`AUVoiceIO`) ducks other macOS apps for as long as it runs.
    /// Keep standard capture (zero ducking) at rest, and only enable VPIO while the user is
    /// actively dictating or CTO is speaking aloud.
    var shouldUseVoiceProcessing: Bool {
        guard phase.isActive, !isMuted else { return false }
        return lock.withLock { recording != nil || isRoomVoiceAudible }
    }
    /// Injectable factory for audio capture backends in unit tests.
    var audioCaptureBackendFactory: () -> CTOAudioCaptureBackend = { AVAudioEngineCaptureBackend() }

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
    private var goalTranscriptionsInProgress = 0
    private var transcriptionDeadline: TimeInterval = 0
    private var draftDeadline: TimeInterval = 0
    /// Replaces speech recognition in tests.
    var transcriptionForTesting: ((@escaping (String) -> Void) -> Void)?
    /// Changes when the voice mode stops, so results that arrive later are ignored.
    private var session = 0
    /// Incremented whenever the user cancels an active dictation/transcription so late STT callbacks are dropped.
    private var dictationGeneration = 0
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
        gesture = CTOPushToTalkGesture(
            mode: preferences.pushToTalkMode,
            isDoubleTapEnabled: preferences.doubleTapToLock
        )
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
        activeGestureIntent = nil
        pendingGestureIntent = .standard
        transcriptionsInProgress = 0
        goalTranscriptionsInProgress = 0
        activeDictationIntent = .standard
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
        case .hotkeysSuspended(let suspended):
            isSuspendingHotkeys = suspended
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
        activeGestureIntent = nil
        pendingGestureIntent = .standard
        isMuted = false
        isCTOThinking = false
        transcriptionsInProgress = 0
        goalTranscriptionsInProgress = 0
        activeDictationIntent = .standard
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
        gesture.mode = updated.pushToTalkMode
        gesture.isDoubleTapEnabled = updated.doubleTapToLock
        guard phase.isActive else { return }
        if updated.triggerMode != previous.triggerMode
            || updated.pushToTalkMode != previous.pushToTalkMode
            || updated.pushToTalkKey != previous.pushToTalkKey
            || updated.goalPushToTalkKey != previous.goalPushToTalkKey
            || updated.doubleTapToLock != previous.doubleTapToLock {
            gesture.reset()
            activeGestureIntent = nil
            pendingGestureIntent = .standard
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
            activeGestureIntent = nil
            pendingGestureIntent = .standard
            discardRecording()
            onLiveTranscriptChanged?("")
        }
        refreshIdlePhase()
    }

    private func refreshIdlePhase() {
        guard phase.isActive else { return }
        holdSpeechWhileDictating()
        reportActivity()
        let activeRecording = lock.withLock { recording }
        let isRecording = activeRecording != nil
        if let activeRecording {
            activeDictationIntent = activeRecording.intent
        } else if goalTranscriptionsInProgress > 0 {
            activeDictationIntent = .goal
        } else if gesture.isRecording, let activeGestureIntent {
            activeDictationIntent = activeGestureIntent
        } else {
            activeDictationIntent = .standard
        }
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
            let label = preferences.pushToTalkKey.displayLabel
            phase = preferences.pushToTalkMode == .toggle ? .readyToToggle(label) : .readyToHold(label)
        } else {
            phase = .listening
        }
        syncAudioCaptureModeIfNeeded()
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
        syncAudioCaptureModeIfNeeded()
    }

    // MARK: - Push-to-Talk

    /// Returns whether the press is meant for this tab, even when it cannot record.
    @discardableResult
    func pressPushToTalk(at time: TimeInterval, intent: CTOVoiceDictationIntent = .standard) -> Bool {
        guard dictationRouter.recipient(forPressAt: time) == speakerID || gesture.isRecording else { return false }
        if !gesture.isRecording {
            guard phase.isActive, !isMuted else { return true }
            if case .error = phase { return true }
            activeGestureIntent = intent
        }
        pendingGestureIntent = activeGestureIntent ?? intent
        perform(gesture.press(at: time))
        if !gesture.isRecording && !gesture.isKeyDown { activeGestureIntent = nil }
        return true
    }

    func releasePushToTalk(at time: TimeInterval) {
        perform(gesture.release(at: time))
        if !gesture.isRecording && !gesture.isKeyDown { activeGestureIntent = nil }
    }

    private func perform(_ actions: [CTOPushToTalkGesture.Action]) {
        for action in actions {
            switch action {
            case .start: startDictation(intent: pendingGestureIntent)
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
                if !self.gesture.isRecording && !self.gesture.isKeyDown { self.activeGestureIntent = nil }
            }
        }
    }

    private func startDictation(intent: CTOVoiceDictationIntent = .standard) {
        // Pressed again before the end of the previous tail: that sentence is complete.
        finishRecording()
        // The voice stops before the recording starts, so that it is not part of it.
        speechFloor.hold(until: ProcessInfo.processInfo.systemUptime + Self.releaseTail, by: speakerID)
        guard lock.withLock({ startRecordingLocked(intent: intent) }) else {
            gesture.reset()
            activeGestureIntent = nil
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
        guard phase.isActive else { return }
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

    private func activeShortcutBinding() -> CTOVoiceKeyBinding? {
        switch activeGestureIntent {
        case .goal:
            return preferences.goalPushToTalkKey
        case .standard:
            return preferences.triggerMode == .pushToTalk ? preferences.pushToTalkKey : nil
        case nil:
            return nil
        }
    }

    /// Whether a recording, release tail, transcription, or unconfirmed draft can currently be cancelled.
    public var hasCancellableDictation: Bool {
        gesture.isRecording
            || lock.withLock { recording != nil }
            || transcriptionsInProgress > 0
            || hasDraftInReview
    }

    /// Immediately cancels any ongoing dictation (hold, locked, release tail, transcription, or pending draft).
    /// Returns `true` if something was active and cancelled.
    @discardableResult
    public func cancelActiveDictation() -> Bool {
        guard hasCancellableDictation else { return false }
        dictationGeneration += 1
        gesture.reset()
        activeGestureIntent = nil
        pendingGestureIntent = .standard
        discardRecording()
        transcriptionsInProgress = 0
        goalTranscriptionsInProgress = 0
        activeDictationIntent = .standard
        onLiveTranscriptChanged?("")
        onDictationCancelled?()
        refreshIdlePhase()
        return true
    }

    /// Returns whether the event belongs to the voice mode and must not reach the focused view.
    @discardableResult
    func handlePushToTalkKeyEvent(_ event: NSEvent) -> Bool {
        guard phase.isActive, !isSuspendingHotkeys else { return false }
        // The user is correcting a draft, maybe the one of another tab: keys are for typing.
        if NSApp.keyWindow is CTOVoiceFloatingPanel, !gesture.isRecording { return false }

        if event.type == .keyDown, event.keyCode == 53 {
            return cancelActiveDictation()
        }

        let standardBinding: CTOVoiceKeyBinding? = preferences.triggerMode == .pushToTalk ? preferences.pushToTalkKey : nil
        let goalBinding = preferences.goalPushToTalkKey
        guard standardBinding != nil || goalBinding != nil else { return false }

        switch event.type {
        case .flagsChanged:
            if let active = activeShortcutBinding(), let activeIntent = activeGestureIntent {
                switch active.transitionForFlagsChanged(keyCode: event.keyCode, flags: event.modifierFlags) {
                case .pressed: pressPushToTalk(at: event.timestamp, intent: activeIntent)
                case .released: releasePushToTalk(at: event.timestamp)
                case .none: break
                }
                return false
            }
            if let goalBinding {
                switch goalBinding.transitionForFlagsChanged(keyCode: event.keyCode, flags: event.modifierFlags) {
                case .pressed:
                    pressPushToTalk(at: event.timestamp, intent: .goal)
                    return false
                case .released:
                    releasePushToTalk(at: event.timestamp)
                    return false
                case .none:
                    break
                }
            }
            if let standardBinding {
                switch standardBinding.transitionForFlagsChanged(keyCode: event.keyCode, flags: event.modifierFlags) {
                case .pressed: pressPushToTalk(at: event.timestamp, intent: .standard)
                case .released: releasePushToTalk(at: event.timestamp)
                case .none: break
                }
            }
            return false // never swallow modifiers

        case .keyDown:
            // Check explicit key-combination bindings before interrupting a modifier-only hold
            // so e.g. `⌥ G` (Goal) cleanly takes over if `Option droite` (standard) started first.
            if let goalBinding,
               goalBinding.matchesKeyDown(keyCode: event.keyCode, flags: event.modifierFlags, isRepeat: event.isARepeat) {
                if gesture.isInterruptibleInitialPress, activeGestureIntent == .standard, standardBinding?.isModifierOnly == true {
                    perform(gesture.interruptPress())
                    activeGestureIntent = nil
                }
                if activeGestureIntent == nil || activeGestureIntent == .goal {
                    return pressPushToTalk(at: event.timestamp, intent: .goal)
                }
            }
            if let standardBinding,
               standardBinding.matchesKeyDown(keyCode: event.keyCode, flags: event.modifierFlags, isRepeat: event.isARepeat) {
                if gesture.isInterruptibleInitialPress, activeGestureIntent == .goal, goalBinding?.isModifierOnly == true {
                    perform(gesture.interruptPress())
                    activeGestureIntent = nil
                }
                if activeGestureIntent == nil || activeGestureIntent == .standard {
                    return pressPushToTalk(at: event.timestamp, intent: .standard)
                }
            }
            if let active = activeShortcutBinding() {
                if active.isModifierOnly {
                    // The modifier is being used for a shortcut or a special character, not to speak.
                    perform(gesture.interruptPress())
                    if !gesture.isRecording && !gesture.isKeyDown { activeGestureIntent = nil }
                    return false
                }
                return gesture.isKeyDown && event.keyCode == active.keyCode
            }
            return false

        case .keyUp:
            guard let active = activeShortcutBinding(),
                  active.matchesKeyUp(keyCode: event.keyCode),
                  gesture.isKeyDown else { return false }
            releasePushToTalk(at: event.timestamp)
            return true

        default:
            return false
        }
    }

    // MARK: - Utterances

    /// Fails when another tab is the one listening.
    private func startRecordingLocked(intent: CTOVoiceDictationIntent = .standard) -> Bool {
        guard dictationRouter.begin(by: speakerID) else { return false }
        recording = Utterance(samples: preRoll, intent: intent)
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
            self.onLiveTranscriptChanged?(CTOVoiceTranscriptSanitizer.sanitize(text))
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
        if utterance.intent == .goal {
            goalTranscriptionsInProgress += 1
        }
        transcriptionDeadline = ProcessInfo.processInfo.systemUptime + Self.maximumTranscriptionDelay
            + Double(utterance.samples.count / Self.sampleRate) / 5
        refreshIdlePhase()
        let current = session
        let generation = dictationGeneration
        let intent = utterance.intent
        transcribe(utterance) { [weak self] text in
            guard let self, self.session == current, self.dictationGeneration == generation else { return }
            self.transcriptionsInProgress = max(0, self.transcriptionsInProgress - 1)
            if intent == .goal {
                self.goalTranscriptionsInProgress = max(0, self.goalTranscriptionsInProgress - 1)
            }
            self.deliver(CTOVoiceTranscriptSanitizer.sanitize(text), intent: intent)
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

    private func deliver(_ text: String, intent: CTOVoiceDictationIntent) {
        refreshIdlePhase()
        guard phase.isActive, !isMuted, !text.isEmpty else {
            if !gesture.isRecording { onLiveTranscriptChanged?("") }
            return
        }
        let formatted = Self.formattedUtterance(text, intent: intent)
        // Already speaking again: the previous sentence cannot be reviewed any more, so it goes as it would have.
        let isRecordingAgain = lock.withLock { recording != nil }
        if preferences.reviewMode == .immediate || (isRecordingAgain && preferences.reviewMode == .autoGrace) {
            if !isRecordingAgain { onLiveTranscriptChanged?("") }
            onUtteranceReady?(formatted)
        } else if let onIntentDraftReadyForReview {
            onLiveTranscriptChanged?(text)
            onIntentDraftReadyForReview(text, preferences.reviewMode, intent)
        } else if let onDraftReadyForReview {
            onLiveTranscriptChanged?(formatted)
            onDraftReadyForReview(formatted, preferences.reviewMode)
        } else {
            onUtteranceReady?(formatted)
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
                // Cut any CTO TTS immediately before attaching the transcriber or updating UI.
                self.holdSpeechWhileDictating()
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

    func startAudioCapture() {
        startAudioCapture(preferVoiceProcessing: shouldUseVoiceProcessing)
    }

    private func syncAudioCaptureModeIfNeeded() {
        guard phase.isActive else { return }
        let desired = shouldUseVoiceProcessing
        let shouldRestart: Bool = lock.withLock {
            guard let current = audioCaptureSession else { return false }
            guard requestedVoiceProcessingMode != desired else { return false }
            if !desired && !current.isVoiceProcessingActive {
                // Already running standard capture (e.g. VPIO fell back on this device); no restart needed.
                requestedVoiceProcessingMode = false
                return false
            }
            return true
        }
        if shouldRestart {
            startAudioCapture(preferVoiceProcessing: desired)
        }
    }

    private func startAudioCapture(preferVoiceProcessing: Bool) {
        let previousSession = lock.withLock { audioCaptureSession }
        let captureID = UUID()
        let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self, captureID] buffer in
            self?.processIncomingAudio(buffer, fromSessionID: captureID)
        }

        var result = CTOVoiceAudioCaptureSession.start(
            id: captureID,
            preferVoiceProcessing: preferVoiceProcessing,
            backendFactory: audioCaptureBackendFactory,
            onBuffer: onBuffer
        )

        // If a device refuses simultaneous open while swapping engines, stop the previous one and retry once.
        if case .failure = result, previousSession != nil {
            stopAudioCapture()
            result = CTOVoiceAudioCaptureSession.start(
                id: captureID,
                preferVoiceProcessing: preferVoiceProcessing,
                backendFactory: audioCaptureBackendFactory,
                onBuffer: onBuffer
            )
        }

        switch result {
        case .success(let captureSession):
            // Remove the previous observer before stopping the previous session so teardown cannot trigger a restart.
            if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
            configurationObserver = nil

            lock.withLock {
                audioCaptureSession = captureSession
                requestedVoiceProcessingMode = preferVoiceProcessing
            }
            // Stop the previous session only after the new one is active so the start of an utterance is never clipped.
            if let previousSession, previousSession !== captureSession {
                previousSession.stop()
            }

            // Register AFTER voice processing setup and engine start so configuration changes
            // emitted by `setVoiceProcessingEnabled(true)` do not trigger a restart loop.
            if let observedEngine = captureSession.backend.configurationNotificationObject {
                configurationObserver = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: observedEngine, queue: .main
                ) { [weak self] _ in
                    guard let self, self.phase.isActive else { return }
                    self.startAudioCapture()
                }
            }
            if case .error = phase { phase = .starting("Préparation du micro…") }
            refreshIdlePhase()
        case .failure(let error):
            stopAudioCapture()
            failMicrophone(error.userMessage)
        }
    }

    /// Nothing more can be recorded: what was said before is transcribed, and the dictation is over.
    func failMicrophone(_ message: String) {
        gesture.reset()
        activeGestureIntent = nil
        finishRecording()
        phase = .error(message)
    }

    func stopAudioCapture() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        let sessionToStop = lock.withLock { () -> CTOVoiceAudioCaptureSession? in
            requestedVoiceProcessingMode = false
            defer { audioCaptureSession = nil }
            return audioCaptureSession
        }
        sessionToStop?.stop()
    }

    private func processIncomingAudio(_ buffer: AVAudioPCMBuffer, fromSessionID sessionID: UUID) {
        guard let activeSession = lock.withLock({ audioCaptureSession }), activeSession.id == sessionID else { return }
        let rms = CTOVoiceAudioCaptureSession.rms(of: buffer)
        smoothedLevel = smoothedLevel * 0.65 + min(1, rms * 8) * 0.35
        let level = smoothedLevel
        DispatchQueue.main.async { [weak self] in self?.onAudioLevelChanged?(level) }

        guard let samples = activeSession.convertToPCM16(buffer), !samples.isEmpty else { return }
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

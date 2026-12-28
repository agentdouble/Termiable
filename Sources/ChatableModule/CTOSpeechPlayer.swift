import AVFoundation
import Foundation

// MARK: - Speaking a reply while it is being written

/// Picks the sentences of a growing reply that are complete and have not been spoken yet.
public struct CTOSpeechFeed: Sendable {
    private var spoken = Set<String>()
    private var silenced = false

    public init() {}

    /// Starts a new reply.
    public mutating func reset() { self = CTOSpeechFeed() }

    /// Ignores the rest of the current reply, after the user cut it short.
    public mutating func silence() { silenced = true }

    public mutating func sentences(in reply: String, isComplete: Bool) -> [String] {
        guard !silenced else { return [] }
        var text = reply
        if !isComplete, text.components(separatedBy: "```").count.isMultiple(of: 2),
           let openFence = text.range(of: "```", options: .backwards) {
            text = String(text[..<openFence.lowerBound])
        }
        var found = CTOSpeechTextCleaner.sentences(from: text)
        // The last sentence of an unfinished reply can still grow.
        if !isComplete, !found.isEmpty { found.removeLast() }
        return found.filter { spoken.insert($0).inserted }
    }
}

// MARK: - Playback

/// Speaks sentences one after the other without gaps: the next one is generated while the current one plays.
/// Used from the main queue only.
final class CTOSpeechPlayer: NSObject, CTOSpeechOutput, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onSpeakingChanged: ((Bool) -> Void)?
    var onAudioLevelChanged: ((Float) -> Void)?
    var onDrained: (() -> Void)?
    var volume: Float {
        get { playerNode.volume }
        set { playerNode.volume = newValue }
    }

    private struct Item {
        let text: String
        var mode: CTOVoiceTTSMode
        let preferences: CTOVoicePreferences
    }

    /// Enough speech ahead to stay smooth, little enough to stop generating soon after an interruption.
    private static let maximumBufferedSeconds = 12.0
    /// Without any progress for that long, the voice is stuck and the system one takes over.
    private static let stallTimeout: TimeInterval = 45

    private let daemon: CTOVoiceDaemonClient
    private let appleSynthesizer = AVSpeechSynthesizer()
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let speedUnit = AVAudioUnitTimePitch()
    private var connectedFormat: AVAudioFormat?
    private var hasLevelTap = false
    private var configurationObserver: NSObjectProtocol?
    private var queue: [Item] = []
    private var generation = 0
    private var isSynthesizing = false
    /// Sentence being generated, until its first sound.
    private var unheardItem: Item?
    private var appleUtterance: AVSpeechUtterance?
    private var progress = 0
    private var scheduledBuffers = 0
    private var bufferedSeconds = 0.0
    private var isSpeaking = false

    init(daemon: CTOVoiceDaemonClient) {
        self.daemon = daemon
        super.init()
        appleSynthesizer.delegate = self
        audioEngine.attach(playerNode)
        audioEngine.attach(speedUnit)
        // Plugging headphones in stops the engine and drops what was scheduled.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            guard let self, self.connectedFormat != nil else { return }
            self.removeLevelTap()
            self.connectedFormat = nil
            self.scheduledBuffers = 0
            self.bufferedSeconds = 0
            self.pump()
        }
    }

    deinit {
        removeLevelTap()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    func enqueue(_ sentences: [String], preferences: CTOVoicePreferences) {
        guard !sentences.isEmpty else { return }
        queue += sentences.map { Item(text: $0, mode: preferences.ttsMode, preferences: preferences) }
        pump()
        watchForStall()
    }

    func canSpeak(with preferences: CTOVoicePreferences) -> Bool {
        preferences.ttsMode == .appleNative || !daemon.isStarting
    }

    private var isBusy: Bool { !queue.isEmpty || isSynthesizing || appleUtterance != nil || scheduledBuffers > 0 }

    /// A voice that never answers would keep every other reply waiting.
    private func watchForStall() {
        let (observed, current) = (progress, generation)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallTimeout) { [weak self] in
            guard let self, self.generation == current, self.isBusy else { return }
            guard self.progress == observed, !self.appleSynthesizer.isSpeaking else { return self.watchForStall() }
            let remaining = [self.unheardItem].compactMap { $0 } + self.queue
            self.reset()
            self.queue = remaining.map { Item(text: $0.text, mode: .appleNative, preferences: $0.preferences) }
            self.pump()
            self.watchForStall()
        }
    }

    func stop() {
        reset()
        setSpeaking(false)
    }

    private func reset() {
        generation += 1
        queue.removeAll()
        if isSynthesizing { daemon.cancelSpeech() }
        isSynthesizing = false
        unheardItem = nil
        let hadAppleUtterance = appleUtterance != nil
        appleUtterance = nil
        scheduledBuffers = 0
        bufferedSeconds = 0
        removeLevelTap()
        if connectedFormat != nil { playerNode.stop() }
        if audioEngine.isRunning { audioEngine.stop() }
        if hadAppleUtterance || appleSynthesizer.isSpeaking { appleSynthesizer.stopSpeaking(at: .immediate) }
    }

    /// Starts whatever can start now. Called after every event that may unblock the queue.
    func pump() {
        progress += 1
        guard !isSynthesizing, appleUtterance == nil else { return }
        guard var item = queue.first else {
            if scheduledBuffers == 0 {
                setSpeaking(false)
                onDrained?()
            }
            return
        }
        // The models are still loading: wait for the chosen voice rather than answer with the system one.
        if item.mode != .appleNative, daemon.isStarting { return }
        item.mode = availableMode(for: item.mode)

        if item.mode == .appleNative {
            guard scheduledBuffers == 0 else { return }
            queue.removeFirst()
            speakWithAppleVoice(item)
        } else {
            guard bufferedSeconds < Self.maximumBufferedSeconds else { return }
            queue.removeFirst()
            synthesize(item)
        }
    }

    private func availableMode(for mode: CTOVoiceTTSMode) -> CTOVoiceTTSMode {
        let capabilities = daemon.capabilities
        switch mode {
        case .natural where capabilities.naturalVoice: return .natural
        case .natural, .kokoro: return capabilities.kokoro ? .kokoro : .appleNative
        case .appleNative: return .appleNative
        }
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        if !speaking { onAudioLevelChanged?(0) }
        onSpeakingChanged?(speaking)
    }

    // MARK: Local neural voices

    private func synthesize(_ item: Item) {
        isSynthesizing = true
        unheardItem = item
        let current = generation
        let preferences = item.preferences
        let isFrench = preferences.isFrench
        let voice: String
        if item.mode == .natural {
            voice = preferences.naturalVoice
        } else {
            voice = isFrench && !preferences.kokoroVoice.hasPrefix("ff_") ? "ff_siwis" : preferences.kokoroVoice
        }
        // Kokoro paces itself; the natural voice is sped up at playback, without changing its pitch.
        let playbackRate = item.mode == .natural ? Float(preferences.speechSpeed) : 1
        final class Progress: @unchecked Sendable { var played = false }
        let progress = Progress()

        daemon.synthesize(
            text: item.text,
            engine: item.mode == .natural ? "natural" : "kokoro",
            voice: voice,
            lang: isFrench ? "fr-fr" : "en-us",
            speed: preferences.speechSpeed,
            onChunk: { [weak self] pcm, sampleRate in
                DispatchQueue.main.async {
                    guard let self, self.generation == current else { return }
                    if self.play(pcm, sampleRate: sampleRate, rate: playbackRate) {
                        progress.played = true
                        self.unheardItem = nil
                    }
                }
            },
            completion: { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.generation == current else { return }
                    self.isSynthesizing = false
                    self.unheardItem = nil
                    if !progress.played {
                        self.queue.insert(Item(text: item.text, mode: .appleNative, preferences: preferences), at: 0)
                    }
                    self.pump()
                }
            }
        )
    }

    private func play(_ pcm: Data, sampleRate: Double, rate: Float) -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = Self.buffer(from: pcm, format: format) else { return false }
        if connectedFormat != format {
            removeLevelTap()
            playerNode.stop()
            audioEngine.connect(playerNode, to: speedUnit, format: format)
            audioEngine.connect(speedUnit, to: audioEngine.mainMixerNode, format: format)
            installLevelTap()
            connectedFormat = format
        } else if !hasLevelTap {
            installLevelTap()
        }
        if !audioEngine.isRunning {
            do { try audioEngine.start() } catch { return false }
        }
        speedUnit.rate = rate
        let seconds = Double(buffer.frameLength) / sampleRate
        let current = generation
        progress += 1
        scheduledBuffers += 1
        bufferedSeconds += seconds
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == current, self.scheduledBuffers > 0 else { return }
                self.scheduledBuffers -= 1
                self.bufferedSeconds = max(0, self.bufferedSeconds - seconds)
                self.pump()
            }
        }
        if !playerNode.isPlaying { playerNode.play() }
        setSpeaking(true)
        return true
    }

    private static func buffer(from pcm: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(count)
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                channel[index] = Float(Int16(littleEndian: sample)) / 32_768
            }
        }
        return buffer
    }

    private func installLevelTap() {
        guard !hasLevelTap else { return }
        hasLevelTap = true
        speedUnit.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            let level = Self.normalizedLevel(from: buffer)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isSpeaking else { return }
                self.onAudioLevelChanged?(level)
            }
        }
    }

    private func removeLevelTap() {
        guard hasLevelTap else { return }
        speedUnit.removeTap(onBus: 0)
        hasLevelTap = false
    }

    static func normalizedLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        var sumSquares: Float = 0
        for sample in samples { sumSquares += sample * sample }
        let rms = sqrt(sumSquares / Float(samples.count))
        guard rms > 0.004 else { return 0 }
        return min(1, pow(min(1, rms * 5.2), 0.72))
    }

    static func appleUtterancePulseLevel(wordLength: Int) -> Float {
        let clamped = max(1, min(12, wordLength))
        return 0.48 + Float(clamped - 1) / 11 * 0.40
    }

    // MARK: Apple voice

    private func speakWithAppleVoice(_ item: Item) {
        let utterance = AVSpeechUtterance(string: item.text)
        utterance.voice = Self.bestAppleVoice(french: item.preferences.isFrench)
        utterance.rate = Float(min(0.62, max(0.42, Double(AVSpeechUtteranceDefaultSpeechRate) * item.preferences.speechSpeed)))
        appleUtterance = utterance
        setSpeaking(true)
        appleSynthesizer.speak(utterance)
    }

    private static func bestAppleVoice(french: Bool) -> AVSpeechSynthesisVoice? {
        let region = french ? "fr-FR" : "en-US"
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(french ? "fr" : "en") && !$0.identifier.contains("eloquence") }
            .max { lhs, rhs in
                (lhs.quality.rawValue, lhs.language == region ? 1 : 0) < (rhs.quality.rawValue, rhs.language == region ? 1 : 0)
            } ?? AVSpeechSynthesisVoice(language: region)
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let active = ObjectIdentifier(utterance)
        let pulse = Self.appleUtterancePulseLevel(wordLength: characterRange.length)
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.appleUtterance, ObjectIdentifier(current) == active, self.isSpeaking else { return }
            self.onAudioLevelChanged?(pulse)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finished = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.appleUtterance, ObjectIdentifier(current) == finished else { return }
            self.appleUtterance = nil
            self.pump()
        }
    }
}

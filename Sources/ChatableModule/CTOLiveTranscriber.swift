import AVFoundation
import Foundation
import Speech

/// Live Apple transcription of one single utterance.
///
/// A recognizer is never reused: Apple's analyzer keeps the audio it has not finalized yet, so a session
/// shared by two dictations gives the first sentence back at the start of the second one.
protocol CTOLiveTranscriber: AnyObject, Sendable {
    /// Called on the main queue with the whole text recognized so far.
    var onPartialText: (@Sendable (String) -> Void)? { get set }
    /// Adds 16 kHz mono samples. Safe to call before the recognizer is ready and from any thread.
    func append(_ samples: [Int16])
    /// Ends the utterance and returns its complete text on the main queue, exactly once.
    func finish(_ completion: @escaping @Sendable (String) -> Void)
    func cancel()
}

enum CTOLiveTranscriberFactory {
    static let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    static func make(localeIdentifier: String, contextualTerms: [String]) -> CTOLiveTranscriber? {
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            return AnalyzerUtteranceTranscriber(localeIdentifier: localeIdentifier, contextualTerms: contextualTerms)
        }
        return LegacyUtteranceTranscriber(localeIdentifier: localeIdentifier, contextualTerms: contextualTerms)
    }

    static func buffer(from samples: [Int16]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}

/// Delivers a value once, whichever of the result or the timeout comes first.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (@Sendable (String) -> Void)?

    init(_ completion: @escaping @Sendable (String) -> Void) { self.completion = completion }

    func resolve(_ text: String) {
        let callback = lock.withLock {
            defer { completion = nil }
            return completion
        }
        guard let callback else { return }
        DispatchQueue.main.async { callback(text) }
    }
}

// MARK: - SpeechAnalyzer (macOS 26+)

@available(macOS 26.0, *)
private final class AnalyzerUtteranceTranscriber: CTOLiveTranscriber, @unchecked Sendable {
    private let lock = NSLock()
    private var partialHandler: (@Sendable (String) -> Void)?
    private var finalizedText = ""
    private var volatileText = ""
    private var cancelled = false
    private let input: AsyncStream<[Int16]>.Continuation
    private var work: Task<Void, Never>?

    var onPartialText: (@Sendable (String) -> Void)? {
        get { lock.withLock { partialHandler } }
        set { lock.withLock { partialHandler = newValue } }
    }

    init(localeIdentifier: String, contextualTerms: [String]) {
        // Samples wait in this stream while the analyzer gets ready, so the first words are never lost.
        let (samples, continuation) = AsyncStream<[Int16]>.makeStream()
        input = continuation
        work = Task { [weak self] in
            try? await Self.run(samples, localeIdentifier: localeIdentifier, contextualTerms: contextualTerms) { [weak self] text, isFinal in
                self?.apply(text, isFinal: isFinal)
            }
        }
    }

    func append(_ samples: [Int16]) { input.yield(samples) }

    func finish(_ completion: @escaping @Sendable (String) -> Void) {
        input.finish()
        let once = OneShot(completion)
        Task { [self] in
            await work?.value
            once.resolve(text)
        }
        Task { [self] in
            try? await Task.sleep(for: .seconds(2.5))
            once.resolve(text)
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            partialHandler = nil
        }
        input.finish()
        work?.cancel()
    }

    private var text: String { lock.withLock { combined } }

    private var combined: String {
        [finalizedText, volatileText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func apply(_ piece: String, isFinal: Bool) {
        let update: (String, @Sendable (String) -> Void)? = lock.withLock {
            guard !cancelled else { return nil }
            if isFinal {
                finalizedText += piece
                volatileText = ""
            } else {
                volatileText = piece
            }
            return partialHandler.map { (combined, $0) }
        }
        guard let (text, handler) = update else { return }
        DispatchQueue.main.async { handler(text) }
    }

    private static func run(
        _ samples: AsyncStream<[Int16]>,
        localeIdentifier: String,
        contextualTerms: [String],
        onResult: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeIdentifier))
            ?? Locale(identifier: "fr_FR")
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installation.downloadAndInstall()
        }
        let source = CTOLiveTranscriberFactory.inputFormat
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: source) else { return }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualTerms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualTerms
            try? await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)

        let results = Task {
            for try await result in transcriber.results {
                onResult(String(result.text.characters), result.isFinal)
            }
        }
        let converter = format == source ? nil : AVAudioConverter(from: source, to: format)
        let (analyzerInput, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.start(inputSequence: analyzerInput)
        for await chunk in samples {
            guard let buffer = CTOLiveTranscriberFactory.buffer(from: chunk) else { continue }
            if let converter {
                guard let converted = convert(buffer, with: converter, to: format) else { continue }
                continuation.yield(AnalyzerInput(buffer: converted))
            } else {
                continuation.yield(AnalyzerInput(buffer: buffer))
            }
        }
        continuation.finish()
        if Task.isCancelled {
            await analyzer.cancelAndFinishNow()
            results.cancel()
            return
        }
        // This is what returns the last words of the sentence.
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        _ = try? await results.value
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            outStatus.pointee = consumed ? .noDataNow : .haveData
            defer { consumed = true }
            return consumed ? nil : input
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }
}

// MARK: - SFSpeechRecognizer (macOS 13–25)

private final class LegacyUtteranceTranscriber: CTOLiveTranscriber, @unchecked Sendable {
    private let lock = NSLock()
    private let recognizer: SFSpeechRecognizer
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var partialHandler: (@Sendable (String) -> Void)?
    private var latestText = ""
    private var pendingFinish: OneShot?

    var onPartialText: (@Sendable (String) -> Void)? {
        get { lock.withLock { partialHandler } }
        set { lock.withLock { partialHandler = newValue } }
    }

    init?(localeIdentifier: String, contextualTerms: [String]) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)), recognizer.isAvailable else { return nil }
        self.recognizer = recognizer
        request.shouldReportPartialResults = true
        request.contextualStrings = contextualTerms
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.handle(result, failed: error != nil)
        }
    }

    func append(_ samples: [Int16]) {
        guard let buffer = CTOLiveTranscriberFactory.buffer(from: samples) else { return }
        request.append(buffer)
    }

    func finish(_ completion: @escaping @Sendable (String) -> Void) {
        let once = OneShot(completion)
        lock.withLock { pendingFinish = once }
        request.endAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
            once.resolve(lock.withLock { latestText })
            task?.cancel()
        }
    }

    func cancel() {
        lock.withLock { partialHandler = nil }
        task?.cancel()
    }

    private func handle(_ result: SFSpeechRecognitionResult?, failed: Bool) {
        let (text, handler, finish) = lock.withLock {
            if let result { latestText = result.bestTranscription.formattedString }
            let done = failed || result?.isFinal == true
            return (latestText, result == nil ? nil : partialHandler, done ? pendingFinish : nil)
        }
        if let handler { DispatchQueue.main.async { handler(text) } }
        finish?.resolve(text)
    }
}

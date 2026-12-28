import AVFoundation
import Foundation

/// Abstraction over `AVAudioEngine` + `AVAudioInputNode` so voice-processing setup,
/// format negotiation, fallback, and teardown can be tested without microphone hardware.
protocol CTOAudioCaptureBackend: AnyObject {
    var isVoiceProcessingEnabled: Bool { get }
    var isVoiceProcessingBypassed: Bool { get set }
    var isRunning: Bool { get }
    /// Object posted with `.AVAudioEngineConfigurationChange` when the audio route changes.
    var configurationNotificationObject: AnyObject? { get }

    func setVoiceProcessingEnabled(_ enabled: Bool) throws
    func inputOutputFormat() -> AVAudioFormat
    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    )
    func removeInputTap()
    func prepare()
    func start() throws
    func stop()
}

final class AVAudioEngineCaptureBackend: CTOAudioCaptureBackend {
    private let engine = AVAudioEngine()
    private var tapInstalled = false

    var isVoiceProcessingEnabled: Bool { engine.inputNode.isVoiceProcessingEnabled }

    var isVoiceProcessingBypassed: Bool {
        get { engine.inputNode.isVoiceProcessingBypassed }
        set { engine.inputNode.isVoiceProcessingBypassed = newValue }
    }

    var isRunning: Bool { engine.isRunning }
    var configurationNotificationObject: AnyObject? { engine }

    func setVoiceProcessingEnabled(_ enabled: Bool) throws {
        try engine.inputNode.setVoiceProcessingEnabled(enabled)
    }

    func inputOutputFormat() -> AVAudioFormat {
        engine.inputNode.outputFormat(forBus: 0)
    }

    func installInputTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) {
        engine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, _ in
            handler(buffer)
        }
        tapInstalled = true
    }

    func removeInputTap() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    func prepare() {
        engine.prepare()
    }

    func start() throws {
        try engine.start()
    }

    func stop() {
        engine.stop()
    }
}

/// Configured microphone capture session with macOS Voice Processing (AEC + voice isolation)
/// and automatic fallback to standard capture when an audio device does not support VPIO.
final class CTOVoiceAudioCaptureSession: @unchecked Sendable {
    enum StartError: Error, Equatable {
        case noActiveMicrophone
        case unsupportedFormat
        case engineStartFailed(String)

        var userMessage: String {
            switch self {
            case .noActiveMicrophone:
                return "Aucun microphone actif détecté."
            case .unsupportedFormat:
                return "Format audio du microphone non pris en charge."
            case .engineStartFailed(let detail):
                return "Impossible de démarrer le micro : \(detail)"
            }
        }
    }

    static let tapBufferSize: AVAudioFrameCount = 1024

    let backend: CTOAudioCaptureBackend
    let tapFormat: AVAudioFormat
    let isVoiceProcessingActive: Bool

    private let converterLock = NSLock()
    private var converter: AVAudioConverter

    private init(
        backend: CTOAudioCaptureBackend,
        tapFormat: AVAudioFormat,
        converter: AVAudioConverter,
        isVoiceProcessingActive: Bool
    ) {
        self.backend = backend
        self.tapFormat = tapFormat
        self.converter = converter
        self.isVoiceProcessingActive = isVoiceProcessingActive
    }

    /// Starts capture with macOS voice processing enabled first; if the device rejects VPIO,
    /// produces an invalid format, or fails to start, retries cleanly on a fresh backend without VPIO.
    static func start(
        preferVoiceProcessing: Bool = true,
        backendFactory: () -> CTOAudioCaptureBackend = { AVAudioEngineCaptureBackend() },
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> Result<CTOVoiceAudioCaptureSession, StartError> {
        if preferVoiceProcessing {
            switch startSingleAttempt(
                enableVoiceProcessing: true,
                backendFactory: backendFactory,
                onBuffer: onBuffer
            ) {
            case .success(let session):
                return .success(session)
            case .failure:
                // Fall back cleanly on a fresh AVAudioEngine when the current hardware/virtual
                // device does not support Apple's VoiceProcessingIO unit.
                break
            }
        }
        return startSingleAttempt(
            enableVoiceProcessing: false,
            backendFactory: backendFactory,
            onBuffer: onBuffer
        )
    }

    private static func startSingleAttempt(
        enableVoiceProcessing: Bool,
        backendFactory: () -> CTOAudioCaptureBackend,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> Result<CTOVoiceAudioCaptureSession, StartError> {
        let backend = backendFactory()

        if enableVoiceProcessing {
            do {
                try backend.setVoiceProcessingEnabled(true)
            } catch {
                backend.stop()
                return .failure(.engineStartFailed(error.localizedDescription))
            }
            backend.isVoiceProcessingBypassed = false
        }

        // Query the bus format AFTER voice processing is enabled: VPIO changes the input node's
        // channel count and/or sample rate (typically to mono float32 at the device sample rate).
        let hardwareFormat = backend.inputOutputFormat()
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            backend.stop()
            return .failure(.noActiveMicrophone)
        }

        guard let (tapFormat, converter) = resolveTapFormatAndConverter(from: hardwareFormat) else {
            backend.stop()
            return .failure(.unsupportedFormat)
        }

        backend.installInputTap(bufferSize: tapBufferSize, format: tapFormat, handler: onBuffer)
        backend.prepare()
        do {
            try backend.start()
        } catch {
            backend.removeInputTap()
            backend.stop()
            return .failure(.engineStartFailed(error.localizedDescription))
        }

        return .success(CTOVoiceAudioCaptureSession(
            backend: backend,
            tapFormat: tapFormat,
            converter: converter,
            isVoiceProcessingActive: enableVoiceProcessing && backend.isVoiceProcessingEnabled && !backend.isVoiceProcessingBypassed
        ))
    }

    /// Picks a tap format compatible with both the hardware bus and conversion to 16 kHz mono PCM16.
    static func resolveTapFormatAndConverter(
        from hardwareFormat: AVAudioFormat
    ) -> (tapFormat: AVAudioFormat, converter: AVAudioConverter)? {
        let targetFormat = CTOLiveTranscriberFactory.inputFormat
        if let converter = AVAudioConverter(from: hardwareFormat, to: targetFormat) {
            return (hardwareFormat, converter)
        }
        // Some multi-channel interfaces have no default downmix layout for AVAudioConverter;
        // request mono at the hardware sample rate so the bus stays rate-matched.
        if hardwareFormat.channelCount != 1,
           let monoFormat = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 1),
           let converter = AVAudioConverter(from: monoFormat, to: targetFormat) {
            return (monoFormat, converter)
        }
        return nil
    }

    func stop() {
        backend.removeInputTap()
        backend.stop()
    }

    func convertToPCM16(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }
        let targetFormat = CTOLiveTranscriberFactory.inputFormat
        let activeConverter: AVAudioConverter? = converterLock.withLock {
            if converter.inputFormat == buffer.format {
                return converter
            }
            guard let rebuilt = AVAudioConverter(from: buffer.format, to: targetFormat) else {
                return nil
            }
            converter = rebuilt
            return rebuilt
        }
        guard let activeConverter else { return nil }

        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * targetFormat.sampleRate / buffer.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        let status = activeConverter.convert(to: output, error: &error) { _, outStatus in
            outStatus.pointee = consumed ? .noDataNow : .haveData
            defer { consumed = true }
            return consumed ? nil : input
        }
        guard status != .error, output.frameLength > 0, let data = output.int16ChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }

    static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.frameLength > 0 else { return 0 }
        if let channel = buffer.floatChannelData?[0] {
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        }
        if let channel = buffer.int16ChannelData?[0] {
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            let sum = samples.reduce(Float(0)) { acc, sample in
                let normalized = Float(sample) / 32_768
                return acc + normalized * normalized
            }
            return sqrt(sum / Float(samples.count))
        }
        return 0
    }
}

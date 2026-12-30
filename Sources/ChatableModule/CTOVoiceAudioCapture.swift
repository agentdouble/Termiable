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
    func configureMinimalOtherAudioDucking()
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

    func configureMinimalOtherAudioDucking() {
        if #available(macOS 14.0, *) {
            engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false,
                    duckingLevel: .min
                )
        }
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

    let id: UUID
    let backend: CTOAudioCaptureBackend
    let tapFormat: AVAudioFormat
    let isVoiceProcessingActive: Bool

    private let converterLock = NSLock()
    private var converter: AVAudioConverter

    private init(
        id: UUID,
        backend: CTOAudioCaptureBackend,
        tapFormat: AVAudioFormat,
        converter: AVAudioConverter,
        isVoiceProcessingActive: Bool
    ) {
        self.id = id
        self.backend = backend
        self.tapFormat = tapFormat
        self.converter = converter
        self.isVoiceProcessingActive = isVoiceProcessingActive
    }

    /// Starts capture with optional macOS voice processing; when `preferVoiceProcessing` is true
    /// and the device rejects VPIO, produces an invalid format, or fails to start, retries cleanly
    /// on a fresh backend without VPIO.
    static func start(
        id: UUID = UUID(),
        preferVoiceProcessing: Bool = true,
        backendFactory: () -> CTOAudioCaptureBackend = { AVAudioEngineCaptureBackend() },
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> Result<CTOVoiceAudioCaptureSession, StartError> {
        if preferVoiceProcessing {
            switch startSingleAttempt(
                id: id,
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
            id: id,
            enableVoiceProcessing: false,
            backendFactory: backendFactory,
            onBuffer: onBuffer
        )
    }

    private static func startSingleAttempt(
        id: UUID,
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
            backend.configureMinimalOtherAudioDucking()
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
            id: id,
            backend: backend,
            tapFormat: tapFormat,
            converter: converter,
            isVoiceProcessingActive: enableVoiceProcessing && backend.isVoiceProcessingEnabled && !backend.isVoiceProcessingBypassed
        ))
    }

    /// Picks a tap format matching the hardware bus and a mono-input converter to 16 kHz mono PCM16.
    /// Multi-channel inputs (notably macOS VoiceProcessingIO's 9-ch `DiscreteInOrder` bus and
    /// 3-ch built-in mic arrays) are downmixed to mono before resampling because `AVAudioConverter`
    /// silently outputs all zeros when converting `DiscreteInOrder` layouts to mono without a map.
    static func resolveTapFormatAndConverter(
        from hardwareFormat: AVAudioFormat
    ) -> (tapFormat: AVAudioFormat, converter: AVAudioConverter)? {
        let targetFormat = CTOLiveTranscriberFactory.inputFormat
        let converterInputFormat: AVAudioFormat
        if hardwareFormat.channelCount == 1 {
            converterInputFormat = hardwareFormat
        } else if let monoFormat = AVAudioFormat(standardFormatWithSampleRate: hardwareFormat.sampleRate, channels: 1) {
            converterInputFormat = monoFormat
        } else {
            converterInputFormat = hardwareFormat
        }
        guard let converter = AVAudioConverter(from: converterInputFormat, to: targetFormat) else {
            return nil
        }
        if converterInputFormat.channelCount > 1 {
            converter.channelMap = [0]
        }
        return (hardwareFormat, converter)
    }

    func stop() {
        backend.removeInputTap()
        backend.stop()
    }

    func convertToPCM16(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }
        let targetFormat = CTOLiveTranscriberFactory.inputFormat
        let sourceBuffer = Self.downmixToMonoIfNeeded(buffer) ?? buffer
        let activeConverter: AVAudioConverter? = converterLock.withLock {
            if converter.inputFormat == sourceBuffer.format {
                return converter
            }
            guard let rebuilt = AVAudioConverter(from: sourceBuffer.format, to: targetFormat) else {
                return nil
            }
            if sourceBuffer.format.channelCount > 1 {
                rebuilt.channelMap = [0]
            }
            converter = rebuilt
            return rebuilt
        }
        guard let activeConverter else { return nil }

        let capacity = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * targetFormat.sampleRate / sourceBuffer.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = sourceBuffer
        let status = activeConverter.convert(to: output, error: &error) { _, outStatus in
            outStatus.pointee = consumed ? .noDataNow : .haveData
            defer { consumed = true }
            return consumed ? nil : input
        }
        guard status != .error, output.frameLength > 0, let data = output.int16ChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }

    /// Downmixes multi-channel PCM buffers to a 1-channel Float32 buffer at the same sample rate.
    /// Averages only active (non-silent) channels so VPIO replicated buses keep unity gain and
    /// multi-input interfaces with a single active mic channel do not lose gain.
    static func downmixToMonoIfNeeded(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)
        guard channelCount > 1, frameCount > 0, buffer.format.sampleRate > 0 else { return nil }
        guard let monoFormat = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = monoBuffer.floatChannelData?[0] else { return nil }
        monoBuffer.frameLength = buffer.frameLength

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            if buffer.format.isInterleaved {
                guard let src = buffer.floatChannelData?[0] else { return nil }
                var activeChannels: [Int] = []
                for ch in 0..<channelCount {
                    var hasSignal = false
                    for frame in 0..<frameCount where src[frame * channelCount + ch] != 0 {
                        hasSignal = true
                        break
                    }
                    if hasSignal { activeChannels.append(ch) }
                }
                if activeChannels.isEmpty {
                    dst.initialize(repeating: 0, count: frameCount)
                } else {
                    let scale = 1.0 / Float(activeChannels.count)
                    for frame in 0..<frameCount {
                        let base = frame * channelCount
                        var sum: Float = 0
                        for ch in activeChannels { sum += src[base + ch] }
                        dst[frame] = sum * scale
                    }
                }
                return monoBuffer
            } else {
                guard let channels = buffer.floatChannelData else { return nil }
                var activeChannels: [UnsafeMutablePointer<Float>] = []
                activeChannels.reserveCapacity(channelCount)
                for ch in 0..<channelCount {
                    let ptr = channels[ch]
                    var hasSignal = false
                    for frame in 0..<frameCount where ptr[frame] != 0 {
                        hasSignal = true
                        break
                    }
                    if hasSignal { activeChannels.append(ptr) }
                }
                if activeChannels.isEmpty {
                    dst.initialize(repeating: 0, count: frameCount)
                } else if activeChannels.count == 1 {
                    dst.update(from: activeChannels[0], count: frameCount)
                } else {
                    let scale = 1.0 / Float(activeChannels.count)
                    for frame in 0..<frameCount {
                        var sum: Float = 0
                        for ptr in activeChannels { sum += ptr[frame] }
                        dst[frame] = sum * scale
                    }
                }
                return monoBuffer
            }
        case .pcmFormatInt16:
            if buffer.format.isInterleaved {
                guard let src = buffer.int16ChannelData?[0] else { return nil }
                var activeChannels: [Int] = []
                for ch in 0..<channelCount {
                    var hasSignal = false
                    for frame in 0..<frameCount where src[frame * channelCount + ch] != 0 {
                        hasSignal = true
                        break
                    }
                    if hasSignal { activeChannels.append(ch) }
                }
                if activeChannels.isEmpty {
                    dst.initialize(repeating: 0, count: frameCount)
                } else {
                    let scale = 1.0 / (Float(activeChannels.count) * 32_768)
                    for frame in 0..<frameCount {
                        let base = frame * channelCount
                        var sum: Float = 0
                        for ch in activeChannels { sum += Float(src[base + ch]) }
                        dst[frame] = sum * scale
                    }
                }
                return monoBuffer
            } else {
                guard let channels = buffer.int16ChannelData else { return nil }
                var activeChannels: [UnsafeMutablePointer<Int16>] = []
                activeChannels.reserveCapacity(channelCount)
                for ch in 0..<channelCount {
                    let ptr = channels[ch]
                    var hasSignal = false
                    for frame in 0..<frameCount where ptr[frame] != 0 {
                        hasSignal = true
                        break
                    }
                    if hasSignal { activeChannels.append(ptr) }
                }
                if activeChannels.isEmpty {
                    dst.initialize(repeating: 0, count: frameCount)
                } else {
                    let scale = 1.0 / (Float(activeChannels.count) * 32_768)
                    for frame in 0..<frameCount {
                        var sum: Float = 0
                        for ptr in activeChannels { sum += Float(ptr[frame]) }
                        dst[frame] = sum * scale
                    }
                }
                return monoBuffer
            }
        default:
            return nil
        }
    }

    static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        let frameCount = Int(buffer.frameLength)
        let channelCount = max(1, Int(buffer.format.channelCount))
        guard frameCount > 0 else { return 0 }
        if let channels = buffer.floatChannelData {
            if buffer.format.isInterleaved, channelCount > 1 {
                let src = channels[0]
                var peakRMS: Float = 0
                for ch in 0..<channelCount {
                    var sum: Float = 0
                    for frame in 0..<frameCount {
                        let sample = src[frame * channelCount + ch]
                        sum += sample * sample
                    }
                    peakRMS = max(peakRMS, sqrt(sum / Float(frameCount)))
                }
                return peakRMS
            }
            var peakRMS: Float = 0
            for ch in 0..<channelCount {
                let samples = UnsafeBufferPointer(start: channels[ch], count: frameCount)
                let channelRMS = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(frameCount))
                peakRMS = max(peakRMS, channelRMS)
            }
            return peakRMS
        }
        if let channels = buffer.int16ChannelData {
            if buffer.format.isInterleaved, channelCount > 1 {
                let src = channels[0]
                var peakRMS: Float = 0
                for ch in 0..<channelCount {
                    var sum: Float = 0
                    for frame in 0..<frameCount {
                        let normalized = Float(src[frame * channelCount + ch]) / 32_768
                        sum += normalized * normalized
                    }
                    peakRMS = max(peakRMS, sqrt(sum / Float(frameCount)))
                }
                return peakRMS
            }
            var peakRMS: Float = 0
            for ch in 0..<channelCount {
                let samples = UnsafeBufferPointer(start: channels[ch], count: frameCount)
                let sum = samples.reduce(Float(0)) { acc, sample in
                    let normalized = Float(sample) / 32_768
                    return acc + normalized * normalized
                }
                peakRMS = max(peakRMS, sqrt(sum / Float(frameCount)))
            }
            return peakRMS
        }
        return 0
    }
}

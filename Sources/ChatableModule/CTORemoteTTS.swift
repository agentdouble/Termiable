import AppUI
import AVFoundation
import Foundation

public struct CTOSynthesizedAudio: Equatable, Sendable {
    public let data: Data
    public let format: String
    public let mimeType: String
    public let engine: String
    public let voice: String
    public let playbackRate: Double

    public var isEmpty: Bool { data.isEmpty }

    public init(
        data: Data,
        format: String = "m4a",
        mimeType: String = "audio/mp4",
        engine: String,
        voice: String,
        playbackRate: Double = 1.0
    ) {
        self.data = data
        self.format = format
        self.mimeType = mimeType
        self.engine = engine
        self.voice = voice
        self.playbackRate = playbackRate
    }

    public static let empty = CTOSynthesizedAudio(
        data: Data(),
        format: "m4a",
        mimeType: "audio/mp4",
        engine: "none",
        voice: "",
        playbackRate: 1.0
    )
}

public protocol CTORemoteVoiceDaemon: AnyObject, Sendable {
    var capabilities: CTOVoiceCapabilities { get }
    var isStarting: Bool { get }
    var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)? { get set }
    func start() -> Bool
    func stop()
    func synthesize(
        text: String,
        engine: String,
        voice: String,
        lang: String,
        speed: Double,
        onChunk: @escaping @Sendable (_ pcm: Data, _ sampleRate: Double) -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    )
}

extension CTOVoiceDaemonClient: CTORemoteVoiceDaemon {
    public func start() -> Bool {
        start(pythonPath: Self.defaultVenvPythonPath())
    }
}

public enum CTORemoteTTSError: LocalizedError, Equatable {
    case synthesisFailed(String)
    case payloadTooLarge

    public var errorDescription: String? {
        switch self {
        case .synthesisFailed(let reason):
            return "Synthèse vocale CTO indisponible : \(reason)"
        case .payloadTooLarge:
            return "L’audio généré dépasse la limite du canal Control."
        }
    }
}

/// Generates lightweight M4A/AAC audio on macOS using the exact CTO voice configured on this Mac
/// (Qwen3-TTS natural voice, Kokoro 82M, or Apple system voice) for authenticated remote clients (iOS).
public actor CTORemoteTTSService {
    public static let shared = CTORemoteTTSService()

    public static let maxSpokenCharacters = 1800
    public static let maxEncodedAudioBytes = 1_200_000

    private let makeDaemon: @Sendable () -> CTORemoteVoiceDaemon
    private let encodePCMToM4A: @Sendable (_ pcm16LE: Data, _ sampleRate: Int) throws -> Data
    private let synthesizeAppleM4A: @Sendable (_ text: String, _ french: Bool, _ speed: Double) throws -> (data: Data, voice: String)
    private let idleTimeoutNanoseconds: UInt64

    private var daemon: CTORemoteVoiceDaemon?
    private var idleStopTask: Task<Void, Never>?

    public init(
        idleTimeoutSeconds: TimeInterval = 300,
        makeDaemon: @escaping @Sendable () -> CTORemoteVoiceDaemon = { CTOVoiceDaemonClient() },
        encodePCMToM4A: @escaping @Sendable (_ pcm16LE: Data, _ sampleRate: Int) throws -> Data = { pcm, rate in
            try CTORemoteTTSService.defaultEncodePCM16ToM4A(pcm, sampleRate: rate)
        },
        synthesizeAppleM4A: @escaping @Sendable (_ text: String, _ french: Bool, _ speed: Double) throws -> (data: Data, voice: String) = { text, french, speed in
            try CTORemoteTTSService.defaultSynthesizeAppleM4A(text: text, french: french, speed: speed)
        }
    ) {
        self.idleTimeoutNanoseconds = UInt64(max(1, idleTimeoutSeconds) * 1_000_000_000)
        self.makeDaemon = makeDaemon
        self.encodePCMToM4A = encodePCMToM4A
        self.synthesizeAppleM4A = synthesizeAppleM4A
    }

    /// Cleans Markdown and internal Goal comments into plain natural speech text, capped for network transport.
    public static func cleanSpokenText(from rawMarkdown: String, maxCharacters: Int = maxSpokenCharacters) -> String {
        let stripped = KanbanMarkdownRenderer.strippingInternalGoalComments(from: rawMarkdown)
        let sentences = CTOSpeechTextCleaner.sentences(from: stripped)
        guard !sentences.isEmpty else { return "" }
        var pieces: [String] = []
        var total = 0
        for sentence in sentences {
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let addition = pieces.isEmpty ? trimmed.count : trimmed.count + 1
            if !pieces.isEmpty && total + addition > maxCharacters {
                break
            }
            if pieces.isEmpty && trimmed.count > maxCharacters {
                pieces.append(String(trimmed.prefix(maxCharacters)))
                break
            }
            pieces.append(trimmed)
            total += addition
        }
        return pieces.joined(separator: " ")
    }

    public func stop() {
        idleStopTask?.cancel()
        idleStopTask = nil
        daemon?.stop()
        daemon = nil
    }

    public func synthesize(text rawText: String, preferences: CTOVoicePreferences) async throws -> CTOSynthesizedAudio {
        let spoken = Self.cleanSpokenText(from: rawText)
        guard !spoken.isEmpty else {
            return .empty
        }

        if preferences.ttsMode != .appleNative,
           let neural = try await synthesizeWithNeuralDaemonIfAvailable(text: spoken, preferences: preferences) {
            scheduleIdleShutdown()
            guard neural.data.count <= Self.maxEncodedAudioBytes else {
                throw CTORemoteTTSError.payloadTooLarge
            }
            return neural
        }

        let apple = try synthesizeAppleM4A(spoken, preferences.isFrench, preferences.speechSpeed)
        guard !apple.data.isEmpty else {
            throw CTORemoteTTSError.synthesisFailed("aucun échantillon audio généré.")
        }
        guard apple.data.count <= Self.maxEncodedAudioBytes else {
            throw CTORemoteTTSError.payloadTooLarge
        }
        return CTOSynthesizedAudio(
            data: apple.data,
            format: "m4a",
            mimeType: "audio/mp4",
            engine: "apple",
            voice: apple.voice,
            playbackRate: 1.0
        )
    }

    private func scheduleIdleShutdown() {
        idleStopTask?.cancel()
        let delay = idleTimeoutNanoseconds
        idleStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.stop()
        }
    }

    private func readyDaemon(timeoutSeconds: TimeInterval = 8.0) async -> (CTORemoteVoiceDaemon, CTOVoiceCapabilities)? {
        let client: CTORemoteVoiceDaemon
        if let existing = daemon {
            client = existing
        } else {
            let created = makeDaemon()
            daemon = created
            client = created
        }

        if client.capabilities.daemonConnected {
            return (client, client.capabilities)
        }

        guard client.start() else {
            return nil
        }

        if client.capabilities.daemonConnected {
            return (client, client.capabilities)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if client.capabilities.daemonConnected {
                return (client, client.capabilities)
            }
            if !client.isStarting && !client.capabilities.daemonConnected {
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return client.capabilities.daemonConnected ? (client, client.capabilities) : nil
    }

    private func resolveNeuralEngine(
        preferred: CTOVoiceTTSMode,
        preferences: CTOVoicePreferences,
        capabilities: CTOVoiceCapabilities
    ) -> (engine: String, voice: String, playbackRate: Double)? {
        switch preferred {
        case .natural where capabilities.naturalVoice:
            return ("natural", preferences.naturalVoice, preferences.speechSpeed)
        case .natural, .kokoro:
            guard capabilities.kokoro else { return nil }
            let voice = (preferences.isFrench && !preferences.kokoroVoice.hasPrefix("ff_") && !preferences.kokoroVoice.hasPrefix("fm_"))
                ? "ff_siwis"
                : preferences.kokoroVoice
            return ("kokoro", voice, 1.0)
        case .appleNative:
            return nil
        }
    }

    private func synthesizeWithNeuralDaemonIfAvailable(
        text: String,
        preferences: CTOVoicePreferences
    ) async throws -> CTOSynthesizedAudio? {
        guard let (client, caps) = await readyDaemon(),
              let resolved = resolveNeuralEngine(preferred: preferences.ttsMode, preferences: preferences, capabilities: caps) else {
            return nil
        }

        let lang = preferences.isFrench ? "fr-fr" : "en-us"
        let speed = preferences.speechSpeed

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            var pcm = Data()
            var sampleRate: Int = 24_000

            func append(_ chunk: Data, rate: Double) {
                lock.lock()
                if rate > 0 { sampleRate = Int(rate.rounded()) }
                pcm.append(chunk)
                lock.unlock()
            }

            func snapshot() -> (Data, Int) {
                lock.lock()
                defer { lock.unlock() }
                return (pcm, sampleRate)
            }
        }

        let collector = Collector()
        let outcome: Result<Void, Error> = await withCheckedContinuation { continuation in
            client.synthesize(
                text: text,
                engine: resolved.engine,
                voice: resolved.voice,
                lang: lang,
                speed: speed,
                onChunk: { chunk, rate in
                    collector.append(chunk, rate: rate)
                },
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }

        guard case .success = outcome else {
            return nil
        }
        let (pcm, sampleRate) = collector.snapshot()
        guard pcm.count >= MemoryLayout<Int16>.size else {
            return nil
        }
        let encoded = try encodePCMToM4A(pcm, sampleRate)
        guard !encoded.isEmpty else {
            return nil
        }
        return CTOSynthesizedAudio(
            data: encoded,
            format: "m4a",
            mimeType: "audio/mp4",
            engine: resolved.engine,
            voice: resolved.voice,
            playbackRate: resolved.playbackRate
        )
    }

    // MARK: - Native Audio Conversion Helpers

    private static func makePrivateScratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("termiable-cto-tts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    public static func defaultEncodePCM16ToM4A(_ pcm16LE: Data, sampleRate: Int) throws -> Data {
        let count = pcm16LE.count / MemoryLayout<Int16>.size
        guard count > 0 else { return Data() }
        var samples = [Int16](repeating: 0, count: count)
        pcm16LE.withUnsafeBytes { raw in
            for idx in 0..<count {
                let value = raw.loadUnaligned(fromByteOffset: idx * 2, as: Int16.self)
                samples[idx] = Int16(littleEndian: value)
            }
        }
        let dir = try makePrivateScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = dir.appendingPathComponent("speech.wav")
        let m4aURL = dir.appendingPathComponent("speech.m4a")
        try CTOVoiceWAVWriter.writePCM16Mono(samples, sampleRate: max(8_000, sampleRate), to: wavURL)
        try convertAudioFileToM4A(input: wavURL, output: m4aURL)
        return try Data(contentsOf: m4aURL)
    }

    public static func defaultSynthesizeAppleM4A(text: String, french: Bool, speed: Double) throws -> (data: Data, voice: String) {
        let dir = try makePrivateScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let textURL = dir.appendingPathComponent("input.txt")
        let aiffURL = dir.appendingPathComponent("speech.aiff")
        let m4aURL = dir.appendingPathComponent("speech.m4a")
        try text.write(to: textURL, atomically: true, encoding: .utf8)

        let preferredName = CTOSpeechPlayer.bestAppleVoice(french: french)?.name
        let fallbackName = french ? "Thomas" : "Samantha"
        let clampedRate = String(Int(round(min(280, max(120, 185.0 * speed)))))

        var candidateVoices: [String?] = []
        if let preferredName, !preferredName.isEmpty {
            candidateVoices.append(preferredName)
        }
        if candidateVoices.first != fallbackName {
            candidateVoices.append(fallbackName)
        }
        candidateVoices.append(nil)

        var chosenVoice = preferredName ?? fallbackName
        var succeeded = false
        for candidate in candidateVoices {
            try? FileManager.default.removeItem(at: aiffURL)
            var args = ["-r", clampedRate, "-f", textURL.path, "-o", aiffURL.path]
            if let candidate {
                args = ["-v", candidate] + args
            }
            if runProcess("/usr/bin/say", arguments: args),
               FileManager.default.fileExists(atPath: aiffURL.path) {
                chosenVoice = candidate ?? "system"
                succeeded = true
                break
            }
        }
        guard succeeded else {
            throw CTORemoteTTSError.synthesisFailed("échec de /usr/bin/say.")
        }
        try convertAudioFileToM4A(input: aiffURL, output: m4aURL)
        return (try Data(contentsOf: m4aURL), chosenVoice)
    }

    private static func convertAudioFileToM4A(input: URL, output: URL) throws {
        guard runProcess(
            "/usr/bin/afconvert",
            arguments: ["-f", "m4af", "-d", "aac", "-b", "48000", input.path, output.path]
        ), FileManager.default.fileExists(atPath: output.path) else {
            throw CTORemoteTTSError.synthesisFailed("échec de conversion AAC (/usr/bin/afconvert).")
        }
    }

    private static func runProcess(_ executable: String, arguments: [String]) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}

import AppKit
import AppUI
import AVFoundation
import Darwin
import Foundation
import Speech

// MARK: - Voice Configuration & State

public enum CTOVoiceTriggerMode: String, Codable, Equatable, CaseIterable, Sendable {
    case pushToTalk
    case handsFreeVAD

    public var title: String {
        switch self {
        case .pushToTalk: return "Appuyer pour parler (Push-to-Talk)"
        case .handsFreeVAD: return "Mains libres (Silero VAD)"
        }
    }
}

public enum CTOVoiceKeyTransition: Equatable, Sendable {
    case none
    case pressed
    case released
}

/// Configurable hardware key or modifier binding for Push-to-Talk.
public struct CTOVoiceKeyBinding: Codable, Equatable, Sendable {
    public let keyCode: UInt16
    public let isModifierOnly: Bool
    public let modifierMaskRawValue: UInt
    public let displayLabel: String

    public init(
        keyCode: UInt16,
        isModifierOnly: Bool,
        modifierMaskRawValue: UInt = 0,
        displayLabel: String
    ) {
        self.keyCode = keyCode
        self.isModifierOnly = isModifierOnly
        self.modifierMaskRawValue = modifierMaskRawValue
        self.displayLabel = displayLabel
    }

    public static let rightOption = CTOVoiceKeyBinding(
        keyCode: 61,
        isModifierOnly: true,
        modifierMaskRawValue: NSEvent.ModifierFlags.option.rawValue,
        displayLabel: "Option droite (⌥)"
    )

    public static let rightCommand = CTOVoiceKeyBinding(
        keyCode: 54,
        isModifierOnly: true,
        modifierMaskRawValue: NSEvent.ModifierFlags.command.rawValue,
        displayLabel: "Commande droite (⌘)"
    )

    public static let fnKey = CTOVoiceKeyBinding(
        keyCode: 63,
        isModifierOnly: true,
        modifierMaskRawValue: NSEvent.ModifierFlags.function.rawValue,
        displayLabel: "Fn"
    )

    public static let modifierKeyCodes: [UInt16: (flag: NSEvent.ModifierFlags, label: String)] = [
        61: (.option, "Option droite (⌥)"),
        58: (.option, "Option gauche (⌥)"),
        54: (.command, "Commande droite (⌘)"),
        55: (.command, "Commande gauche (⌘)"),
        60: (.shift, "Maj droite (⇧)"),
        56: (.shift, "Maj gauche (⇧)"),
        62: (.control, "Contrôle droit (⌃)"),
        59: (.control, "Contrôle gauche (⌃)"),
        63: (.function, "Fn"),
    ]

    public func transitionForFlagsChanged(keyCode incomingCode: UInt16, flags: NSEvent.ModifierFlags) -> CTOVoiceKeyTransition {
        guard isModifierOnly, incomingCode == keyCode else { return .none }
        let expectedFlag = NSEvent.ModifierFlags(rawValue: modifierMaskRawValue)
        let isDown = flags.intersection(.deviceIndependentFlagsMask).contains(expectedFlag)
        return isDown ? .pressed : .released
    }

    public func matchesKeyDown(keyCode incomingCode: UInt16, flags: NSEvent.ModifierFlags, isRepeat: Bool) -> Bool {
        guard !isModifierOnly, !isRepeat, incomingCode == keyCode else { return false }
        let significant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let actual = flags.intersection(significant)
        let expected = NSEvent.ModifierFlags(rawValue: modifierMaskRawValue).intersection(significant)
        return actual == expected
    }

    public func matchesKeyUp(keyCode incomingCode: UInt16) -> Bool {
        guard !isModifierOnly else { return false }
        return incomingCode == keyCode
    }

    public static func capture(from event: NSEvent) -> CTOVoiceKeyBinding? {
        if event.type == .flagsChanged {
            guard let info = modifierKeyCodes[event.keyCode] else { return nil }
            let isDown = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(info.flag)
            guard isDown else { return nil }
            return CTOVoiceKeyBinding(
                keyCode: event.keyCode,
                isModifierOnly: true,
                modifierMaskRawValue: info.flag.rawValue,
                displayLabel: info.label
            )
        }
        if event.type == .keyDown {
            // Escape cancels binding capture
            guard event.keyCode != 53 else { return nil }
            let significant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
            let mods = event.modifierFlags.intersection(significant)
            let keyName = Self.readableKeyName(for: event)
            var prefix = ""
            if mods.contains(.control) { prefix += "⌃" }
            if mods.contains(.option) { prefix += "⌥" }
            if mods.contains(.shift) { prefix += "⇧" }
            if mods.contains(.command) { prefix += "⌘" }
            let label = prefix.isEmpty ? keyName : "\(prefix) \(keyName)"
            return CTOVoiceKeyBinding(
                keyCode: event.keyCode,
                isModifierOnly: false,
                modifierMaskRawValue: mods.rawValue,
                displayLabel: label
            )
        }
        return nil
    }

    private static func readableKeyName(for event: NSEvent) -> String {
        switch event.keyCode {
        case 49: return "Espace"
        case 36, 76: return "Entrée"
        case 48: return "Tab"
        case 51: return "Effacer"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default:
            let chars = (event.charactersIgnoringModifiers ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return chars.isEmpty ? "Touche #\(event.keyCode)" : chars.uppercased()
        }
    }
}

public enum CTOVoiceReviewMode: String, Codable, Equatable, CaseIterable, Sendable {
    case autoGrace
    case manual
    case immediate

    public var title: String {
        switch self {
        case .autoGrace: return "Auto 2,5 s (éditable)"
        case .manual: return "Relire avant envoi (↩)"
        case .immediate: return "Envoi immédiat"
        }
    }
}

public enum CTOVoiceVocabulary {
    public static let baseTechnicalTerms: [String] = [
        "Termiable", "Chatable", "CTO", "CTA", "AGY", "Antigravity", "Claude", "Codex",
        "Peekaboo", "MCP", "Silero", "Kokoro", "Whisper", "Kanban", "SoftwareFactory",
        "Git", "worktree", "commit", "push", "pull request", "PR", "rebase", "merge",
        "SSH", "agentia", "radis", "Caffeine", "ovh3", "Tailscale", "tmux", "Docker",
        "Swift", "SwiftUI", "AppKit", "React", "Next.js", "TypeScript", "Python",
        "Supabase", "PostgreSQL", "API", "endpoint", "frontend", "backend", "refactor",
        "build", "deploy", "staging", "prod", "dev", "headless", "orchestrateur",
    ]

    public static func mergedTerms(
        dynamicTerms: [String],
        customCSV: String
    ) -> [String] {
        let custom = customCSV
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var result: [String] = []
        for raw in custom + dynamicTerms + baseTechnicalTerms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
            if result.count >= 80 { break }
        }
        return result
    }

    public static func whisperInitialPrompt(
        language: String,
        dynamicTerms: [String],
        customCSV: String
    ) -> String {
        let terms = mergedTerms(dynamicTerms: dynamicTerms, customCSV: customCSV).prefix(45).joined(separator: ", ")
        if language.lowercased().hasPrefix("fr") {
            return "Vocabulaire technique : \(terms)."
        }
        return "Technical vocabulary: \(terms)."
    }
}

public enum CTOVoiceSTTMode: String, Codable, Equatable, CaseIterable, Sendable {
    case appleSpeechAnalyzer
    case whisperTurbo

    public var title: String {
        switch self {
        case .appleSpeechAnalyzer: return "Apple SpeechAnalyzer (direct)"
        case .whisperTurbo: return "Whisper Turbo (segments)"
        }
    }
}

public enum CTOVoiceTTSMode: String, Codable, Equatable, CaseIterable, Sendable {
    case kokoro
    case appleNative

    public var title: String {
        switch self {
        case .kokoro: return "Kokoro 82M (voix naturelle)"
        case .appleNative: return "Voix native Apple"
        }
    }
}

public struct CTOVoicePreferences: Equatable, Sendable {
    public var triggerMode: CTOVoiceTriggerMode
    public var pushToTalkKey: CTOVoiceKeyBinding
    public var reviewMode: CTOVoiceReviewMode
    public var showFloatingOverlay: Bool
    public var customVocabulary: String
    public var sttMode: CTOVoiceSTTMode
    public var ttsMode: CTOVoiceTTSMode
    public var kokoroVoice: String
    public var speechSpeed: Double
    public var silenceDuration: TimeInterval
    public var localeIdentifier: String

    public init(
        triggerMode: CTOVoiceTriggerMode = .pushToTalk,
        pushToTalkKey: CTOVoiceKeyBinding = .rightOption,
        reviewMode: CTOVoiceReviewMode = .autoGrace,
        showFloatingOverlay: Bool = true,
        customVocabulary: String = "",
        sttMode: CTOVoiceSTTMode = .whisperTurbo,
        ttsMode: CTOVoiceTTSMode = .kokoro,
        kokoroVoice: String = "ff_siwis",
        speechSpeed: Double = 1.05,
        silenceDuration: TimeInterval = 1.1,
        localeIdentifier: String = "fr-FR"
    ) {
        self.triggerMode = triggerMode
        self.pushToTalkKey = pushToTalkKey
        self.reviewMode = reviewMode
        self.showFloatingOverlay = showFloatingOverlay
        self.customVocabulary = customVocabulary
        self.sttMode = sttMode
        self.ttsMode = ttsMode
        self.kokoroVoice = kokoroVoice
        self.speechSpeed = speechSpeed
        self.silenceDuration = silenceDuration
        self.localeIdentifier = localeIdentifier
    }

    private enum Keys {
        static let prefsVersion = "termia.cto.voice.prefsVersion"
        static let triggerMode = "termia.cto.voice.triggerMode"
        static let pushToTalkKey = "termia.cto.voice.pushToTalkKey"
        static let reviewMode = "termia.cto.voice.reviewMode"
        static let showFloatingOverlay = "termia.cto.voice.showFloatingOverlay"
        static let customVocabulary = "termia.cto.voice.customVocabulary"
        static let sttMode = "termia.cto.voice.sttMode"
        static let ttsMode = "termia.cto.voice.ttsMode"
        static let kokoroVoice = "termia.cto.voice.kokoroVoice"
        static let speechSpeed = "termia.cto.voice.speechSpeed"
        static let silenceDuration = "termia.cto.voice.silenceDuration"
        static let locale = "termia.cto.voice.locale"
    }

    private static let currentPrefsVersion = 2

    public static func load(from defaults: UserDefaults = .standard) -> CTOVoicePreferences {
        let storedVersion = defaults.integer(forKey: Keys.prefsVersion)
        let trigger = defaults.string(forKey: Keys.triggerMode).flatMap(CTOVoiceTriggerMode.init(rawValue:)) ?? .pushToTalk
        let pttKey: CTOVoiceKeyBinding
        if let data = defaults.data(forKey: Keys.pushToTalkKey),
           let decoded = try? JSONDecoder().decode(CTOVoiceKeyBinding.self, from: data) {
            pttKey = decoded
        } else {
            pttKey = .rightOption
        }
        let review = defaults.string(forKey: Keys.reviewMode).flatMap(CTOVoiceReviewMode.init(rawValue:)) ?? .autoGrace
        var overlay = defaults.object(forKey: Keys.showFloatingOverlay) as? Bool ?? true
        let customVocab = defaults.string(forKey: Keys.customVocabulary) ?? ""
        var stt = defaults.string(forKey: Keys.sttMode).flatMap(CTOVoiceSTTMode.init(rawValue:)) ?? .whisperTurbo
        let tts = defaults.string(forKey: Keys.ttsMode).flatMap(CTOVoiceTTSMode.init(rawValue:)) ?? .kokoro
        var voice = defaults.string(forKey: Keys.kokoroVoice) ?? "ff_siwis"
        let speed = defaults.object(forKey: Keys.speechSpeed) as? Double ?? 1.05
        let silence = defaults.object(forKey: Keys.silenceDuration) as? Double ?? 1.1
        let locale = defaults.string(forKey: Keys.locale) ?? "fr-FR"
        let effectiveLocale = locale.isEmpty ? "fr-FR" : locale

        // One-time migration from v1 builds where `kokoro_voices[:12]` accidentally omitted `ff_siwis`
        // (persisting English `af_alloy`) and defaulted to `appleSpeechAnalyzer`.
        var migrated = false
        if storedVersion < currentPrefsVersion {
            if effectiveLocale.lowercased().hasPrefix("fr"), !voice.hasPrefix("ff_") {
                voice = "ff_siwis"
                migrated = true
            }
            if stt == .appleSpeechAnalyzer {
                stt = .whisperTurbo
                migrated = true
            }
            if !overlay {
                overlay = true
                migrated = true
            }
        }

        let prefs = CTOVoicePreferences(
            triggerMode: trigger,
            pushToTalkKey: pttKey,
            reviewMode: review,
            showFloatingOverlay: overlay,
            customVocabulary: customVocab,
            sttMode: stt,
            ttsMode: tts,
            kokoroVoice: voice.isEmpty ? "ff_siwis" : voice,
            speechSpeed: min(1.5, max(0.75, speed)),
            silenceDuration: min(2.5, max(0.5, silence)),
            localeIdentifier: effectiveLocale
        )
        if storedVersion < currentPrefsVersion {
            if migrated {
                prefs.save(to: defaults)
            } else {
                defaults.set(currentPrefsVersion, forKey: Keys.prefsVersion)
            }
        }
        return prefs
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(Self.currentPrefsVersion, forKey: Keys.prefsVersion)
        defaults.set(triggerMode.rawValue, forKey: Keys.triggerMode)
        if let encoded = try? JSONEncoder().encode(pushToTalkKey) {
            defaults.set(encoded, forKey: Keys.pushToTalkKey)
        }
        defaults.set(reviewMode.rawValue, forKey: Keys.reviewMode)
        defaults.set(showFloatingOverlay, forKey: Keys.showFloatingOverlay)
        defaults.set(customVocabulary, forKey: Keys.customVocabulary)
        defaults.set(sttMode.rawValue, forKey: Keys.sttMode)
        defaults.set(ttsMode.rawValue, forKey: Keys.ttsMode)
        defaults.set(kokoroVoice, forKey: Keys.kokoroVoice)
        defaults.set(speechSpeed, forKey: Keys.speechSpeed)
        defaults.set(silenceDuration, forKey: Keys.silenceDuration)
        defaults.set(localeIdentifier, forKey: Keys.locale)
    }
}

public struct CTOVoiceCapabilities: Equatable, Sendable {
    public var daemonConnected: Bool = false
    public var sileroVAD: Bool = false
    public var kokoro: Bool = false
    public var whisperTurbo: Bool = false
    public var kokoroVoices: [String] = []
    public var appleSpeechAvailable: Bool = false

    public init(
        daemonConnected: Bool = false,
        sileroVAD: Bool = false,
        kokoro: Bool = false,
        whisperTurbo: Bool = false,
        kokoroVoices: [String] = [],
        appleSpeechAvailable: Bool = false
    ) {
        self.daemonConnected = daemonConnected
        self.sileroVAD = sileroVAD
        self.kokoro = kokoro
        self.whisperTurbo = whisperTurbo
        self.kokoroVoices = kokoroVoices
        self.appleSpeechAvailable = appleSpeechAvailable
    }
}

public enum CTOVoicePhase: Equatable, Sendable {
    case off
    case starting(String)
    case listening
    case readyToHold(String)
    case userSpeaking
    case transcribing
    case thinking
    case assistantSpeaking
    case muted
    case error(String)

    public var isActive: Bool {
        if case .off = self { return false }
        return true
    }

    public var displayLabel: String {
        switch self {
        case .off: return "Vocal inactif"
        case .starting(let detail): return detail
        case .listening: return "À l’écoute…"
        case .readyToHold(let keyLabel): return "Maintenir \(keyLabel) pour parler"
        case .userSpeaking: return "Enregistrement…"
        case .transcribing: return "Transcription…"
        case .thinking: return "CTO réfléchit…"
        case .assistantSpeaking: return "CTO parle…"
        case .muted: return "Micro en pause"
        case .error(let msg): return msg
        }
    }
}

// MARK: - Pure Utterance VAD State Machine (Unit-Tested)

public enum CTOVADEvent: Equatable, Sendable {
    case speechStarted
    case speechEnded(duration: TimeInterval)
}

/// Deterministic speech/silence detector fed by Silero VAD probabilities (or RMS energy fallback).
public struct CTOVADStateMachine: Sendable {
    public var speechThreshold: Float
    public var silenceDuration: TimeInterval
    public var minimumSpeechDuration: TimeInterval
    public var postAssistantCooldown: TimeInterval

    public private(set) var isSpeechActive = false
    private var speechStartedAt: TimeInterval?
    private var lastSpeechAt: TimeInterval?
    private var cooldownUntil: TimeInterval = 0

    public init(
        speechThreshold: Float = 0.45,
        silenceDuration: TimeInterval = 1.1,
        minimumSpeechDuration: TimeInterval = 0.25,
        postAssistantCooldown: TimeInterval = 0.4
    ) {
        self.speechThreshold = speechThreshold
        self.silenceDuration = silenceDuration
        self.minimumSpeechDuration = minimumSpeechDuration
        self.postAssistantCooldown = postAssistantCooldown
    }

    public mutating func reset() {
        isSpeechActive = false
        speechStartedAt = nil
        lastSpeechAt = nil
    }

    public mutating func noteAssistantStoppedSpeaking(at now: TimeInterval) {
        reset()
        cooldownUntil = now + postAssistantCooldown
    }

    public mutating func process(
        probability: Float,
        at now: TimeInterval,
        gated: Bool
    ) -> CTOVADEvent? {
        if gated || now < cooldownUntil {
            if isSpeechActive {
                reset()
            }
            return nil
        }

        let speaking = probability >= speechThreshold
        if speaking {
            lastSpeechAt = now
            if !isSpeechActive {
                isSpeechActive = true
                speechStartedAt = now
                return .speechStarted
            }
            return nil
        }

        guard isSpeechActive, let started = speechStartedAt, let last = lastSpeechAt else {
            return nil
        }
        if now - last >= silenceDuration {
            let duration = last - started
            reset()
            if duration >= minimumSpeechDuration {
                return .speechEnded(duration: duration)
            }
        }
        return nil
    }
}

// MARK: - WAV Encoding Helper (16 kHz Mono PCM16)

public enum CTOVoiceWAVWriter {
    public static func writePCM16Mono(_ samples: [Int16], sampleRate: Int = 16_000, to url: URL) throws {
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize
        let byteRate = UInt32(sampleRate * 2)
        var header = Data(capacity: 44 + Int(dataSize))
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
        header.appendLittleEndian(chunkSize)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // WAVE
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // fmt 
        header.appendLittleEndian(UInt32(16))
        header.appendLittleEndian(UInt16(1)) // PCM
        header.appendLittleEndian(UInt16(1)) // mono
        header.appendLittleEndian(UInt32(sampleRate))
        header.appendLittleEndian(byteRate)
        header.appendLittleEndian(UInt16(2)) // block align
        header.appendLittleEndian(UInt16(16)) // bits per sample
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // data
        header.appendLittleEndian(dataSize)
        samples.withUnsafeBytes { ptr in
            header.append(contentsOf: ptr)
        }
        try header.write(to: url, options: .atomic)
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

// MARK: - Local Voice Daemon Client (Silero VAD + Kokoro 82M + Whisper Turbo)

public final class CTOVoiceDaemonClient: @unchecked Sendable {
    public var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)?
    public var onVADResult: ((Float, Bool) -> Void)?

    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutReader: StreamingPipeReader?
    private var stderrReader: StreamingPipeReader?
    private var pendingTTS: [String: (Result<(URL, TimeInterval), Error>) -> Void] = [:]
    private var pendingTranscribe: [String: (Result<String, Error>) -> Void] = [:]
    private var _capabilities = CTOVoiceCapabilities()
    private let writeQueue = DispatchQueue(label: "com.agentdouble.termia.cto.voice.daemon.write")

    public var capabilities: CTOVoiceCapabilities {
        lock.lock()
        defer { lock.unlock() }
        return _capabilities
    }

    public static func defaultVenvPythonPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        home.appendingPathComponent(".local/share/termish/voice-venv/bin/python").path
    }

    public static func locateDaemonScript() -> URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Voice/cto_voice_daemon.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        let sourceFallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/voice/cto_voice_daemon.py")
        if FileManager.default.fileExists(atPath: sourceFallback.path) {
            return sourceFallback
        }
        return nil
    }

    public static func locateSetupScript() -> URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Voice/setup_voice_env.sh"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        let sourceFallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/voice/setup_voice_env.sh")
        if FileManager.default.fileExists(atPath: sourceFallback.path) {
            return sourceFallback
        }
        return nil
    }

    public init() {}

    deinit {
        stop()
    }

    public func start(pythonPath: String = defaultVenvPythonPath()) -> Bool {
        lock.lock()
        if process?.isRunning == true {
            lock.unlock()
            return true
        }
        lock.unlock()

        guard FileManager.default.isExecutableFile(atPath: pythonPath),
              let scriptURL = Self.locateDaemonScript() else {
            return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-u", scriptURL.path]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        do {
            try proc.run()
        } catch {
            return false
        }

        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
        let writeHandle = stdinPipe.fileHandleForWriting
        _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)

        var pending = Data()
        let outReader = StreamingPipeReader(pipe: stdoutPipe, label: "com.agentdouble.termia.cto.voice.stdout") { [weak self] chunk in
            pending.append(chunk)
            while let nl = pending.firstIndex(of: 0x0a) {
                let line = Data(pending[..<nl])
                pending.removeSubrange(...nl)
                self?.handleDaemonLine(line)
            }
        }
        let errReader = StreamingPipeReader(pipe: stderrPipe, label: "com.agentdouble.termia.cto.voice.stderr") { _ in }

        proc.terminationHandler = { [weak self] _ in
            self?.handleTermination()
        }

        lock.lock()
        process = proc
        stdinHandle = writeHandle
        stdoutReader = outReader
        stderrReader = errReader
        lock.unlock()
        return true
    }

    public func stop() {
        sendJSON(["op": "shutdown"])
        lock.lock()
        let proc = process
        let handle = stdinHandle
        let out = stdoutReader
        let err = stderrReader
        process = nil
        stdinHandle = nil
        stdoutReader = nil
        stderrReader = nil
        _capabilities = CTOVoiceCapabilities()
        let ttsCallbacks = pendingTTS
        let sttCallbacks = pendingTranscribe
        pendingTTS.removeAll()
        pendingTranscribe.removeAll()
        lock.unlock()

        try? handle?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        out?.finish(timeout: 0.3)
        err?.finish(timeout: 0.3)

        let cancelledError = NSError(domain: "CTOVoiceDaemon", code: -1, userInfo: [NSLocalizedDescriptionKey: "Moteur vocal arrêté."])
        for cb in ttsCallbacks.values { cb(.failure(cancelledError)) }
        for cb in sttCallbacks.values { cb(.failure(cancelledError)) }
    }

    public func sendVADChunk(_ pcm16Data: Data, threshold: Float = 0.45) {
        sendJSON([
            "op": "vad",
            "pcm_b64": pcm16Data.base64EncodedString(),
            "threshold": Double(threshold),
        ])
    }

    public func resetVAD() {
        sendJSON(["op": "vad_reset"])
    }

    public func synthesize(
        text: String,
        voice: String,
        lang: String = "fr-fr",
        speed: Double = 1.05,
        completion: @escaping @Sendable (Result<(URL, TimeInterval), Error>) -> Void
    ) {
        let id = UUID().uuidString
        lock.lock()
        guard process?.isRunning == true else {
            lock.unlock()
            completion(.failure(NSError(domain: "CTOVoiceDaemon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Démon vocal inactif."])))
            return
        }
        pendingTTS[id] = completion
        lock.unlock()

        sendJSON([
            "op": "tts",
            "id": id,
            "text": text,
            "voice": voice,
            "lang": lang,
            "speed": speed,
        ])
    }

    public func transcribe(
        wavURL: URL,
        language: String = "fr",
        initialPrompt: String = "",
        completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) {
        let id = UUID().uuidString
        lock.lock()
        guard process?.isRunning == true else {
            lock.unlock()
            completion(.failure(NSError(domain: "CTOVoiceDaemon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Démon vocal inactif."])))
            return
        }
        pendingTranscribe[id] = completion
        lock.unlock()

        var payload: [String: Any] = [
            "op": "transcribe",
            "id": id,
            "wav_path": wavURL.path,
            "language": language,
        ]
        if !initialPrompt.isEmpty {
            payload["initial_prompt"] = initialPrompt
        }
        sendJSON(payload)
    }

    private func sendJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        var line = data
        line.append(0x0a)
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let handle = self.stdinHandle
            self.lock.unlock()
            guard let handle else { return }
            try? handle.write(contentsOf: line)
        }
    }

    private func handleDaemonLine(_ data: Data) {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = json["event"] as? String else { return }

        switch event {
        case "ready":
            let caps = CTOVoiceCapabilities(
                daemonConnected: true,
                sileroVAD: (json["silero_vad"] as? Bool) ?? false,
                kokoro: (json["kokoro"] as? Bool) ?? false,
                whisperTurbo: (json["whisper_turbo"] as? Bool) ?? false,
                kokoroVoices: (json["kokoro_voices"] as? [String]) ?? [],
                appleSpeechAvailable: Self.isAppleSpeechSupported()
            )
            lock.lock()
            _capabilities = caps
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.onCapabilitiesChanged?(caps)
            }

        case "vad":
            let prob = Float((json["prob"] as? Double) ?? 0.0)
            let speech = (json["speech"] as? Bool) ?? false
            onVADResult?(prob, speech)

        case "tts_ready":
            guard let id = json["id"] as? String else { return }
            lock.lock()
            let cb = pendingTTS.removeValue(forKey: id)
            lock.unlock()
            let path = (json["wav_path"] as? String) ?? ""
            let duration = (json["duration"] as? Double) ?? 0
            if path.isEmpty {
                cb?(.failure(NSError(domain: "CTOVoiceDaemon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Synthèse vide."])))
            } else {
                cb?(.success((URL(fileURLWithPath: path), duration)))
            }

        case "tts_error":
            guard let id = json["id"] as? String else { return }
            lock.lock()
            let cb = pendingTTS.removeValue(forKey: id)
            lock.unlock()
            let msg = (json["error"] as? String) ?? "Erreur Kokoro."
            cb?(.failure(NSError(domain: "CTOVoiceDaemon", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])))

        case "transcript":
            guard let id = json["id"] as? String else { return }
            lock.lock()
            let cb = pendingTranscribe.removeValue(forKey: id)
            lock.unlock()
            cb?(.success((json["text"] as? String) ?? ""))

        case "transcript_error":
            guard let id = json["id"] as? String else { return }
            lock.lock()
            let cb = pendingTranscribe.removeValue(forKey: id)
            lock.unlock()
            let msg = (json["error"] as? String) ?? "Erreur Whisper Turbo."
            cb?(.failure(NSError(domain: "CTOVoiceDaemon", code: 4, userInfo: [NSLocalizedDescriptionKey: msg])))

        default:
            break
        }
    }

    private func handleTermination() {
        lock.lock()
        let ttsCallbacks = pendingTTS
        let sttCallbacks = pendingTranscribe
        pendingTTS.removeAll()
        pendingTranscribe.removeAll()
        _capabilities.daemonConnected = false
        _capabilities.sileroVAD = false
        _capabilities.kokoro = false
        _capabilities.whisperTurbo = false
        let caps = _capabilities
        lock.unlock()

        let err = NSError(domain: "CTOVoiceDaemon", code: 5, userInfo: [NSLocalizedDescriptionKey: "Le moteur vocal local s’est arrêté."])
        for cb in ttsCallbacks.values { cb(.failure(err)) }
        for cb in sttCallbacks.values { cb(.failure(err)) }
        DispatchQueue.main.async { [weak self] in
            self?.onCapabilitiesChanged?(caps)
        }
    }

    public static func isAppleSpeechSupported() -> Bool {
        if #available(macOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        return SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))?.isAvailable ?? false
    }
}

// MARK: - Apple SpeechAnalyzer (macOS 26+) & SFSpeechRecognizer Fallback

@available(macOS 26.0, *)
private final class AppleSpeechAnalyzerLiveSession: @unchecked Sendable {
    var onPartialText: (@Sendable (String) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var sourceFormatKey: String?
    private var consumerTask: Task<Void, Never>?
    private let lock = NSLock()
    private var finalizedPrefix = ""
    private var volatileTail = ""

    func start(localeIdentifier: String, naturalInputFormat: AVAudioFormat?, contextualTerms: [String] = []) async throws {
        let requestedLocale = Locale(identifier: localeIdentifier)
        let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
            ?? Locale(identifier: "fr_FR")

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .progressiveTranscription
        )

        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        if assetStatus == .supported {
            if let installer = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await installer.downloadAndInstall()
            }
        } else if assetStatus == .unsupported {
            throw NSError(domain: "AppleSpeechAnalyzer", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Langue \(resolvedLocale.identifier) non prise en charge par Apple SpeechAnalyzer.",
            ])
        }

        let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: naturalInputFormat
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualTerms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualTerms
            try? await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)

        var continuationRef: AsyncStream<AnalyzerInput>.Continuation?
        let stream = AsyncStream<AnalyzerInput> { cont in
            continuationRef = cont
        }

        lock.withLock {
            self.transcriber = transcriber
            self.analyzer = analyzer
            self.targetFormat = format
            self.inputContinuation = continuationRef
            self.finalizedPrefix = ""
            self.volatileTail = ""
        }

        try await analyzer.start(inputSequence: stream)

        consumerTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { break }
                    let piece = String(result.text.characters)
                    let full = self.applyResult(piece: piece, isFinal: result.isFinal)
                    self.onPartialText?(full)
                }
            } catch {
                self?.onError?(error.localizedDescription)
            }
        }
    }

    func append(buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard let continuation = inputContinuation else {
            lock.unlock()
            return
        }
        let target = targetFormat
        lock.unlock()

        let outBuffer: AVAudioPCMBuffer
        if let target, buffer.format != target {
            guard let converted = convert(buffer: buffer, to: target) else { return }
            outBuffer = converted
        } else {
            guard let copied = copyBuffer(buffer) else { return }
            outBuffer = copied
        }
        continuation.yield(AnalyzerInput(buffer: outBuffer))
    }

    func currentTranscript() -> String {
        lock.lock()
        defer { lock.unlock() }
        return combinedLocked()
    }

    func consumeUtteranceTranscript() -> String {
        lock.lock()
        let text = combinedLocked()
        finalizedPrefix = ""
        volatileTail = ""
        lock.unlock()
        return text
    }

    func stop() {
        lock.lock()
        let cont = inputContinuation
        let analyzerRef = analyzer
        let task = consumerTask
        inputContinuation = nil
        analyzer = nil
        transcriber = nil
        consumerTask = nil
        converter = nil
        sourceFormatKey = nil
        lock.unlock()

        cont?.finish()
        task?.cancel()
        if let analyzerRef {
            Task { await analyzerRef.cancelAndFinishNow() }
        }
    }

    private func applyResult(piece: String, isFinal: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        let cleaned = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            if !cleaned.isEmpty {
                if finalizedPrefix.isEmpty {
                    finalizedPrefix = cleaned
                } else {
                    finalizedPrefix += " " + cleaned
                }
            }
            volatileTail = ""
        } else {
            volatileTail = cleaned
        }
        return combinedLocked()
    }

    private func combinedLocked() -> String {
        let parts = [finalizedPrefix, volatileTail]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: " ")
    }

    private func convert(buffer: AVAudioPCMBuffer, to target: AVAudioFormat) -> AVAudioPCMBuffer? {
        let key = "\(buffer.format.sampleRate)-\(buffer.format.channelCount)-\(buffer.format.commonFormat.rawValue)-\(buffer.format.isInterleaved)"
        lock.lock()
        if sourceFormatKey != key || converter == nil {
            converter = AVAudioConverter(from: buffer.format, to: target)
            sourceFormatKey = key
        }
        let conv = converter
        lock.unlock()
        guard let conv else { return nil }

        let ratio = target.sampleRate / max(1, buffer.format.sampleRate)
        let frameCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frameCapacity) else { return nil }
        var error: NSError?
        var consumed = false
        let status = conv.convert(to: converted, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, converted.frameLength > 0 else { return nil }
        return converted
    }

    private func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let byteCount = Int(buffer.frameLength) * Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        if buffer.format.isInterleaved {
            if let src = buffer.audioBufferList.pointee.mBuffers.mData,
               let dst = copy.audioBufferList.pointee.mBuffers.mData {
                memcpy(dst, src, byteCount)
            }
        } else {
            let channels = Int(buffer.format.channelCount)
            if let srcF = buffer.floatChannelData, let dstF = copy.floatChannelData {
                for ch in 0..<channels {
                    memcpy(dstF[ch], srcF[ch], Int(buffer.frameLength) * MemoryLayout<Float>.size)
                }
            } else if let srcI = buffer.int16ChannelData, let dstI = copy.int16ChannelData {
                for ch in 0..<channels {
                    memcpy(dstI[ch], srcI[ch], Int(buffer.frameLength) * MemoryLayout<Int16>.size)
                }
            }
        }
        return copy
    }
}

/// Legacy on-device recognizer fallback for macOS 13–25.
private final class LegacyOnDeviceSpeechSession: @unchecked Sendable {
    var onPartialText: (@Sendable (String) -> Void)?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()
    private var latestText = ""

    func start(localeIdentifier: String) throws {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              recognizer.isAvailable else {
            throw NSError(domain: "LegacySpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Reconnaissance vocale Apple indisponible."])
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        self.recognizer = recognizer
        self.request = req
        self.latestText = ""
        self.task = recognizer.recognitionTask(with: req) { [weak self] result, _ in
            guard let self, let result else { return }
            let text = result.bestTranscription.formattedString
            self.lock.lock()
            self.latestText = text
            self.lock.unlock()
            self.onPartialText?(text)
        }
    }

    func append(buffer: AVAudioPCMBuffer) {
        request?.append(buffer)
    }

    func consumeUtteranceTranscript(restartLocale: String) -> String {
        lock.lock()
        let text = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        latestText = ""
        lock.unlock()
        stop()
        try? start(localeIdentifier: restartLocale)
        return text
    }

    func stop() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}

// MARK: - Pipelined Natural Speech Output (Kokoro 82M + Apple AVSpeechSynthesizer Fallback)

private final class CTOSpeechOutputPlayer: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onSpeakingChanged: ((Bool) -> Void)?

    private let daemon: CTOVoiceDaemonClient
    private let appleSynthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var currentTempFile: URL?
    private var queue: [(text: String, mode: CTOVoiceTTSMode, voice: String, speed: Double, lang: String)] = []
    private var prefetched: (index: Int, wavURL: URL)?
    private var isSpeaking = false
    private var generation = 0

    init(daemon: CTOVoiceDaemonClient) {
        self.daemon = daemon
        super.init()
        appleSynthesizer.delegate = self
    }

    func enqueue(markdown: String, preferences: CTOVoicePreferences) {
        let sentences = CTOSpeechTextCleaner.sentences(from: markdown)
        guard !sentences.isEmpty else { return }
        let lang = preferences.localeIdentifier.lowercased().hasPrefix("fr") ? "fr-fr" : "en-us"
        let effectiveVoice: String
        if lang == "fr-fr" && !preferences.kokoroVoice.hasPrefix("ff_") && !preferences.kokoroVoice.hasPrefix("fm_") {
            effectiveVoice = "ff_siwis"
        } else {
            effectiveVoice = preferences.kokoroVoice
        }
        for sentence in sentences {
            queue.append((sentence, preferences.ttsMode, effectiveVoice, preferences.speechSpeed, lang))
        }
        if !isSpeaking {
            playNext()
        }
    }

    func stopImmediately() {
        generation += 1
        queue.removeAll()
        if let prefetched {
            try? FileManager.default.removeItem(at: prefetched.wavURL)
            self.prefetched = nil
        }
        audioPlayer?.stop()
        audioPlayer = nil
        cleanupCurrentTempFile()
        if appleSynthesizer.isSpeaking {
            appleSynthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            isSpeaking = false
            onSpeakingChanged?(false)
        }
    }

    private func playNext() {
        guard !queue.isEmpty else {
            if isSpeaking {
                isSpeaking = false
                onSpeakingChanged?(false)
            }
            return
        }

        if !isSpeaking {
            isSpeaking = true
            onSpeakingChanged?(true)
        }

        let item = queue.removeFirst()
        let gen = generation

        let useKokoro = (item.mode == .kokoro) && daemon.capabilities.kokoro
        if useKokoro {
            if let ready = prefetched {
                prefetched = nil
                playWavFile(ready.wavURL, generation: gen)
                prefetchNextIfNeeded(generation: gen)
                return
            }
            daemon.synthesize(text: item.text, voice: item.voice, lang: item.lang, speed: item.speed) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else {
                        if case .success(let pair) = result {
                            try? FileManager.default.removeItem(at: pair.0)
                        }
                        return
                    }
                    switch result {
                    case .success(let pair):
                        self.playWavFile(pair.0, generation: gen)
                        self.prefetchNextIfNeeded(generation: gen)
                    case .failure:
                        self.speakWithAppleVoice(item.text, speed: item.speed, lang: item.lang)
                    }
                }
            }
        } else {
            speakWithAppleVoice(item.text, speed: item.speed, lang: item.lang)
        }
    }

    private func prefetchNextIfNeeded(generation gen: Int) {
        guard prefetched == nil, let next = queue.first,
              next.mode == .kokoro, daemon.capabilities.kokoro else { return }
        daemon.synthesize(text: next.text, voice: next.voice, lang: next.lang, speed: next.speed) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.generation == gen else {
                    if case .success(let pair) = result {
                        try? FileManager.default.removeItem(at: pair.0)
                    }
                    return
                }
                if case .success(let pair) = result {
                    self.prefetched = (0, pair.0)
                }
            }
        }
    }

    private func playWavFile(_ url: URL, generation gen: Int) {
        cleanupCurrentTempFile()
        currentTempFile = url
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            audioPlayer = player
            if !player.play() {
                cleanupCurrentTempFile()
                if generation == gen { playNext() }
            }
        } catch {
            cleanupCurrentTempFile()
            if generation == gen { playNext() }
        }
    }

    private func speakWithAppleVoice(_ text: String, speed: Double, lang: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestAppleVoice(for: lang)
        utterance.rate = Float(min(0.62, max(0.42, Double(AVSpeechUtteranceDefaultSpeechRate) * speed)))
        appleSynthesizer.speak(utterance)
    }

    private static func bestAppleVoice(for lang: String) -> AVSpeechSynthesisVoice? {
        let prefix = lang.lowercased().hasPrefix("fr") ? "fr" : "en"
        let candidates = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix(prefix) && !$0.identifier.contains("eloquence") }
            .sorted { lhs, rhs in
                if lhs.quality.rawValue != rhs.quality.rawValue {
                    return lhs.quality.rawValue > rhs.quality.rawValue
                }
                let lhsFR = lhs.language.lowercased() == "fr-fr"
                let rhsFR = rhs.language.lowercased() == "fr-fr"
                if lhsFR != rhsFR { return lhsFR }
                return lhs.name < rhs.name
            }
        return candidates.first ?? AVSpeechSynthesisVoice(language: prefix == "fr" ? "fr-FR" : "en-US")
    }

    private func cleanupCurrentTempFile() {
        if let url = currentTempFile {
            try? FileManager.default.removeItem(at: url)
            currentTempFile = nil
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.audioPlayer = nil
            self.cleanupCurrentTempFile()
            self.playNext()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            self?.playNext()
        }
    }
}

// MARK: - Unified Local CTO Voice Engine

/// Coordinates local MacBook hands-free voice conversation for a CTO tab:
/// AVAudioEngine mic capture -> Silero VAD (or RMS fallback) -> Apple SpeechAnalyzer / Whisper Turbo ->
/// auto-submit to CTO -> Kokoro 82M (or Apple voice) natural spoken playback.
public final class CTOVoiceEngine: @unchecked Sendable {
    public var onPhaseChanged: ((CTOVoicePhase) -> Void)?
    public var onLiveTranscriptChanged: ((String) -> Void)?
    public var onAudioLevelChanged: ((Float) -> Void)?
    public var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)?
    public var onUtteranceReady: ((String) -> Void)?
    /// Fired when a finalized utterance is ready for optional user editing (in `.autoGrace` or `.manual` review mode).
    public var onDraftReadyForReview: ((String, CTOVoiceReviewMode) -> Void)?
    /// Dynamic contextual vocabulary terms (project names, worker names, SSH machines) to improve French + tech recognition.
    public var dynamicVocabularyTerms: [String] = []

    public private(set) var preferences: CTOVoicePreferences
    public private(set) var phase: CTOVoicePhase = .off {
        didSet {
            if oldValue != phase {
                DispatchQueue.main.async { [weak self, phase] in
                    self?.onPhaseChanged?(phase)
                }
            }
        }
    }
    public private(set) var capabilities = CTOVoiceCapabilities(appleSpeechAvailable: CTOVoiceDaemonClient.isAppleSpeechSupported())
    public private(set) var isMuted = false
    public private(set) var isCTOThinking = false
    public private(set) var isPushToTalkHeld = false
    /// Temporarily pauses Push-to-Talk hotkey handling while the user is binding a new key in Settings.
    public var isSuspendingHotkeys = false

    private let daemon = CTOVoiceDaemonClient()
    private lazy var speechPlayer = CTOSpeechOutputPlayer(daemon: daemon)
    private var audioEngine: AVAudioEngine?
    private var pcm16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var audioConverter: AVAudioConverter?
    private var vadMachine: CTOVADStateMachine
    private let vadLock = NSLock()
    private var preRollPCM: [Int16] = []
    private var utterancePCM: [Int16] = []
    private let maxPreRollSamples = 16_000 / 3 // ~330 ms pre-roll
    private let maxUtteranceSamples = 16_000 * 120 // 120 s cap for long push-to-talk dictation
    private var vadChunkAccumulator = Data()
    private var isAssistantSpeaking = false
    private var pttStartedAt: TimeInterval = 0
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var liveSpeechSession: AnyObject?
    private var legacySpeechSession: LegacyOnDeviceSpeechSession?
    private var activeAppleSTT = false
    private var smoothedLevel: Float = 0

    public init(preferences: CTOVoicePreferences = CTOVoicePreferences.load()) {
        self.preferences = preferences
        self.vadMachine = CTOVADStateMachine(silenceDuration: preferences.silenceDuration)

        daemon.onCapabilitiesChanged = { [weak self] caps in
            guard let self else { return }
            self.capabilities = caps
            self.onCapabilitiesChanged?(caps)
        }
        daemon.onVADResult = { [weak self] prob, _ in
            self?.handleVADProbability(prob)
        }
        speechPlayer.onSpeakingChanged = { [weak self] speaking in
            self?.handleAssistantSpeakingChanged(speaking)
        }
    }

    deinit {
        stop()
    }

    public func updatePreferences(_ updated: CTOVoicePreferences) {
        let sttChanged = updated.sttMode != preferences.sttMode || updated.localeIdentifier != preferences.localeIdentifier
        let triggerChanged = updated.triggerMode != preferences.triggerMode || updated.pushToTalkKey != preferences.pushToTalkKey
        preferences = updated
        preferences.save()
        vadLock.lock()
        vadMachine.silenceDuration = updated.silenceDuration
        vadLock.unlock()
        if phase.isActive {
            if sttChanged {
                restartLiveRecognizerIfNeeded()
            }
            if triggerChanged {
                if isPushToTalkHeld {
                    endPushToTalkHold(cancel: true)
                }
                refreshKeyMonitors()
                refreshIdleListeningPhase()
            }
        }
    }

    public func start() {
        guard !phase.isActive else { return }
        isMuted = false
        isPushToTalkHeld = false
        phase = .starting("Préparation du micro…")

        // Start local Silero VAD + Kokoro 82M + Whisper Turbo daemon in background if installed
        _ = daemon.start()
        refreshKeyMonitors()
        requestPermissionsAndStartAudio()
    }

    public func stop() {
        removeKeyMonitors()
        speechPlayer.stopImmediately()
        stopAudioCapture()
        stopLiveRecognizer()
        daemon.stop()
        vadLock.lock()
        vadMachine.reset()
        preRollPCM.removeAll()
        utterancePCM.removeAll()
        vadChunkAccumulator.removeAll()
        isAssistantSpeaking = false
        isPushToTalkHeld = false
        vadLock.unlock()
        isMuted = false
        isCTOThinking = false
        phase = .off
        DispatchQueue.main.async { [weak self] in
            self?.onLiveTranscriptChanged?("")
            self?.onAudioLevelChanged?(0)
        }
    }

    public func beginPushToTalkHold() {
        guard phase.isActive, !isMuted, !isPushToTalkHeld else { return }
        if isAssistantSpeaking {
            speechPlayer.stopImmediately()
        }
        vadLock.lock()
        isPushToTalkHeld = true
        pttStartedAt = ProcessInfo.processInfo.systemUptime
        utterancePCM = preRollPCM
        preRollPCM.removeAll(keepingCapacity: true)
        vadMachine.reset()
        vadLock.unlock()

        // Clear any leftover live recognizer buffer before starting the new held utterance
        if #available(macOS 26.0, *), let session = liveSpeechSession as? AppleSpeechAnalyzerLiveSession {
            _ = session.consumeUtteranceTranscript()
        } else if let legacy = legacySpeechSession {
            _ = legacy.consumeUtteranceTranscript(restartLocale: preferences.localeIdentifier)
        }
        onLiveTranscriptChanged?("")
        phase = .userSpeaking
    }

    public func endPushToTalkHold(cancel: Bool = false) {
        vadLock.lock()
        guard isPushToTalkHeld else {
            vadLock.unlock()
            return
        }
        isPushToTalkHeld = false
        let heldDuration = ProcessInfo.processInfo.systemUptime - pttStartedAt
        let captured = utterancePCM
        utterancePCM.removeAll(keepingCapacity: true)
        vadLock.unlock()

        if cancel || heldDuration < 0.18 {
            if #available(macOS 26.0, *), let session = liveSpeechSession as? AppleSpeechAnalyzerLiveSession {
                _ = session.consumeUtteranceTranscript()
            } else if let legacy = legacySpeechSession {
                _ = legacy.consumeUtteranceTranscript(restartLocale: preferences.localeIdentifier)
            }
            onLiveTranscriptChanged?("")
            refreshIdleListeningPhase()
            return
        }

        // Small drain delay (160 ms) for Apple SpeechAnalyzer so the very last spoken word before key release is captured.
        if preferences.sttMode == .appleSpeechAnalyzer && activeAppleSTT {
            phase = .transcribing
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                self?.finalizeUtterance(pcmSamples: captured)
            }
        } else {
            finalizeUtterance(pcmSamples: captured)
        }
    }

    private func refreshKeyMonitors() {
        removeKeyMonitors()
        guard phase.isActive, preferences.triggerMode == .pushToTalk else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            return self.handlePushToTalkKeyEvent(event, isGlobal: false) ? nil : event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            _ = self?.handlePushToTalkKeyEvent(event, isGlobal: true)
        }
    }

    private func removeKeyMonitors() {
        if let local = localKeyMonitor {
            NSEvent.removeMonitor(local)
            localKeyMonitor = nil
        }
        if let global = globalKeyMonitor {
            NSEvent.removeMonitor(global)
            globalKeyMonitor = nil
        }
    }

    @discardableResult
    private func handlePushToTalkKeyEvent(_ event: NSEvent, isGlobal: Bool) -> Bool {
        guard phase.isActive, preferences.triggerMode == .pushToTalk, !isSuspendingHotkeys else { return false }

        // Escape cancels an active Push-to-Talk recording without sending
        if event.type == .keyDown, event.keyCode == 53, isPushToTalkHeld {
            endPushToTalkHold(cancel: true)
            return !isGlobal
        }

        let binding = preferences.pushToTalkKey
        switch event.type {
        case .flagsChanged:
            switch binding.transitionForFlagsChanged(keyCode: event.keyCode, flags: event.modifierFlags) {
            case .pressed:
                beginPushToTalkHold()
                return false // never swallow modifier flagsChanged
            case .released:
                endPushToTalkHold(cancel: false)
                return false
            case .none:
                return false
            }

        case .keyDown:
            if binding.matchesKeyDown(keyCode: event.keyCode, flags: event.modifierFlags, isRepeat: event.isARepeat) {
                beginPushToTalkHold()
                return !isGlobal
            }
            if isPushToTalkHeld && !binding.isModifierOnly && event.keyCode == binding.keyCode && event.isARepeat {
                return !isGlobal
            }
            return false

        case .keyUp:
            if binding.matchesKeyUp(keyCode: event.keyCode) && isPushToTalkHeld {
                endPushToTalkHold(cancel: false)
                return !isGlobal
            }
            return false

        default:
            return false
        }
    }

    public func toggleMute() {
        guard phase.isActive else { return }
        isMuted.toggle()
        if isMuted {
            vadLock.lock()
            vadMachine.reset()
            utterancePCM.removeAll()
            vadLock.unlock()
            phase = .muted
            onLiveTranscriptChanged?("")
        } else {
            refreshIdleListeningPhase()
        }
    }

    public func setCTOThinking(_ thinking: Bool) {
        isCTOThinking = thinking
        guard phase.isActive else { return }
        if thinking {
            if !isAssistantSpeaking {
                phase = .thinking
            }
        } else {
            refreshIdleListeningPhase()
        }
    }

    public func speakAssistantResponse(_ markdown: String) {
        guard phase.isActive else { return }
        speechPlayer.enqueue(markdown: markdown, preferences: preferences)
    }

    public func interruptAssistantSpeech() {
        speechPlayer.stopImmediately()
        refreshIdleListeningPhase()
    }

    /// Runs the bundled `setup_voice_env.sh` installer asynchronously so any fresh Mac can install Kokoro 82M + Silero VAD + Whisper Turbo in 1 click.
    public func installLocalRuntime(onProgress: @escaping @Sendable (String) -> Void, onComplete: @escaping @Sendable (Bool, String) -> Void) {
        guard let script = CTOVoiceDaemonClient.locateSetupScript() else {
            onComplete(false, "Script d’installation introuvable dans le bundle.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [script.path]
            var env = ProcessInfo.processInfo.environment
            let extra = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
            env["PATH"] = (extra + [(env["PATH"] ?? "")]).joined(separator: ":")
            proc.environment = env

            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = outPipe
            do {
                try proc.run()
            } catch {
                DispatchQueue.main.async { onComplete(false, error.localizedDescription) }
                return
            }
            try? outPipe.fileHandleForWriting.close()
            var lastLine = ""
            let reader = StreamingPipeReader(pipe: outPipe, label: "com.agentdouble.termia.cto.voice.setup") { data in
                let text = String(decoding: data, as: UTF8.self)
                for line in text.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        lastLine = trimmed
                        DispatchQueue.main.async { onProgress(trimmed) }
                    }
                }
            }
            proc.waitUntilExit()
            reader.finish(timeout: 2.0)
            let ok = proc.terminationStatus == 0
            DispatchQueue.main.async {
                if ok, let self, self.phase.isActive {
                    self.daemon.stop()
                    _ = self.daemon.start()
                }
                onComplete(ok, ok ? "Moteur vocal local prêt (Silero VAD + Kokoro 82M + Whisper Turbo)." : (lastLine.isEmpty ? "Installation échouée." : lastLine))
            }
        }
    }

    // MARK: - Permissions & Audio Capture

    private func requestPermissionsAndStartAudio() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.phase.isActive else { return }
                guard granted else {
                    self.phase = .error("Accès au microphone refusé dans Réglages Système.")
                    return
                }
                SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
                    DispatchQueue.main.async {
                        guard let self, self.phase.isActive else { return }
                        // Enable Apple live preview in BOTH modes (instant captions even when Whisper Turbo refines on release!)
                        let appleOK = (authStatus == .authorized)
                        self.beginAudioPipeline(enableAppleSTT: appleOK)
                    }
                }
            }
        }
    }

    private func beginAudioPipeline(enableAppleSTT: Bool) {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            phase = .error("Aucun microphone actif détecté.")
            return
        }

        audioConverter = AVAudioConverter(from: hwFormat, to: pcm16Format)
        audioEngine = engine

        if enableAppleSTT {
            startLiveRecognizer(naturalFormat: hwFormat)
        } else {
            activeAppleSTT = false
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.processIncomingAudio(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
            refreshIdleListeningPhase()
        } catch {
            stopAudioCapture()
            phase = .error("Impossible de démarrer le micro : \(error.localizedDescription)")
        }
    }

    private func stopAudioCapture() {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        audioConverter = nil
    }

    private func restartLiveRecognizerIfNeeded() {
        stopLiveRecognizer()
        if let engine = audioEngine {
            startLiveRecognizer(naturalFormat: engine.inputNode.outputFormat(forBus: 0))
        } else {
            activeAppleSTT = false
        }
    }

    private func startLiveRecognizer(naturalFormat: AVAudioFormat) {
        stopLiveRecognizer()
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            let session = AppleSpeechAnalyzerLiveSession()
            session.onPartialText = { [weak self] text in
                DispatchQueue.main.async {
                    guard let self, !self.isMuted, !self.isAssistantSpeaking else { return }
                    self.onLiveTranscriptChanged?(text)
                }
            }
            session.onError = { [weak self] _ in
                DispatchQueue.main.async {
                    self?.activeAppleSTT = false
                }
            }
            liveSpeechSession = session
            activeAppleSTT = true
            let locale = preferences.localeIdentifier
            let terms = CTOVoiceVocabulary.mergedTerms(
                dynamicTerms: dynamicVocabularyTerms,
                customCSV: preferences.customVocabulary
            )
            let engineRef = self
            Task {
                do {
                    try await session.start(localeIdentifier: locale, naturalInputFormat: naturalFormat, contextualTerms: terms)
                } catch {
                    DispatchQueue.main.async {
                        engineRef.activeAppleSTT = false
                    }
                }
            }
        } else {
            let legacy = LegacyOnDeviceSpeechSession()
            legacy.onPartialText = { [weak self] text in
                DispatchQueue.main.async {
                    guard let self, !self.isMuted, !self.isAssistantSpeaking else { return }
                    self.onLiveTranscriptChanged?(text)
                }
            }
            if (try? legacy.start(localeIdentifier: preferences.localeIdentifier)) != nil {
                legacySpeechSession = legacy
                activeAppleSTT = true
            } else {
                activeAppleSTT = false
            }
        }
    }

    private func stopLiveRecognizer() {
        activeAppleSTT = false
        if #available(macOS 26.0, *), let session = liveSpeechSession as? AppleSpeechAnalyzerLiveSession {
            session.stop()
        }
        liveSpeechSession = nil
        legacySpeechSession?.stop()
        legacySpeechSession = nil
    }

    // MARK: - Audio Processing & VAD

    private func processIncomingAudio(_ buffer: AVAudioPCMBuffer) {
        // Compute live level meter
        let rms = computeRMS(buffer)
        let normalized = min(1.0, rms * 8.0)
        smoothedLevel = smoothedLevel * 0.65 + normalized * 0.35
        let levelOut = smoothedLevel
        DispatchQueue.main.async { [weak self] in
            self?.onAudioLevelChanged?(levelOut)
        }

        // Convert to 16 kHz mono Int16 PCM
        guard let pcm16 = convertToPCM16(buffer), pcm16.count > 0 else { return }

        if preferences.triggerMode == .pushToTalk {
            vadLock.lock()
            let held = isPushToTalkHeld && !isMuted
            if held {
                if utterancePCM.count < maxUtteranceSamples {
                    utterancePCM.append(contentsOf: pcm16)
                }
            } else {
                preRollPCM.append(contentsOf: pcm16)
                if preRollPCM.count > maxPreRollSamples {
                    preRollPCM.removeFirst(preRollPCM.count - maxPreRollSamples)
                }
            }
            vadLock.unlock()

            // Feed Apple SpeechAnalyzer live ONLY while the Push-to-Talk key is held; never auto-send on silence!
            if held && activeAppleSTT {
                if #available(macOS 26.0, *), let session = liveSpeechSession as? AppleSpeechAnalyzerLiveSession {
                    session.append(buffer: buffer)
                } else {
                    legacySpeechSession?.append(buffer: buffer)
                }
            }
            return
        }

        vadLock.lock()
        let gated = isMuted || isAssistantSpeaking || isCTOThinking
        if !gated {
            if vadMachine.isSpeechActive {
                if utterancePCM.count < maxUtteranceSamples {
                    utterancePCM.append(contentsOf: pcm16)
                }
            } else {
                preRollPCM.append(contentsOf: pcm16)
                if preRollPCM.count > maxPreRollSamples {
                    preRollPCM.removeFirst(preRollPCM.count - maxPreRollSamples)
                }
            }
        }
        vadLock.unlock()

        // Feed Apple SpeechAnalyzer / SFSpeechRecognizer live when active & ungated
        if !gated && activeAppleSTT {
            if #available(macOS 26.0, *), let session = liveSpeechSession as? AppleSpeechAnalyzerLiveSession {
                session.append(buffer: buffer)
            } else {
                legacySpeechSession?.append(buffer: buffer)
            }
        }

        // Feed Silero VAD (512-sample = 1024-byte frames) or fallback to adaptive RMS VAD
        if daemon.capabilities.sileroVAD {
            pcm16.withUnsafeBytes { raw in
                vadLock.lock()
                vadChunkAccumulator.append(contentsOf: raw)
                let shouldSend = vadChunkAccumulator.count >= 2048 // 2 frames (64 ms)
                let chunkToSend: Data? = shouldSend ? vadChunkAccumulator : nil
                if shouldSend { vadChunkAccumulator.removeAll(keepingCapacity: true) }
                vadLock.unlock()
                if let chunkToSend {
                    daemon.sendVADChunk(chunkToSend, threshold: vadMachine.speechThreshold)
                }
            }
        } else {
            // Instant local RMS energy fallback when Silero daemon isn't running
            let pseudoProb: Float = rms > 0.018 ? 0.85 : 0.05
            handleVADProbability(pseudoProb)
        }
    }

    private func handleVADProbability(_ prob: Float) {
        guard preferences.triggerMode == .handsFreeVAD else { return }
        let now = ProcessInfo.processInfo.systemUptime
        vadLock.lock()
        let gated = isMuted || isAssistantSpeaking || isCTOThinking
        let event = vadMachine.process(probability: prob, at: now, gated: gated)
        var capturedSamples: [Int16]? = nil
        if case .speechStarted = event {
            utterancePCM = preRollPCM
            preRollPCM.removeAll(keepingCapacity: true)
        } else if case .speechEnded = event {
            capturedSamples = utterancePCM
            utterancePCM.removeAll(keepingCapacity: true)
        }
        vadLock.unlock()

        guard let event else { return }
        switch event {
        case .speechStarted:
            DispatchQueue.main.async { [weak self] in
                guard let self, self.phase.isActive, !self.isMuted else { return }
                self.phase = .userSpeaking
            }

        case .speechEnded:
            let pcm = capturedSamples ?? []
            daemon.resetVAD()
            DispatchQueue.main.async { [weak self] in
                self?.finalizeUtterance(pcmSamples: pcm)
            }
        }
    }

    private func finalizeUtterance(pcmSamples: [Int16]) {
        guard phase.isActive, !isMuted else { return }

        // Always drain Apple SpeechAnalyzer buffer so next utterance starts clean, and keep its text as fallback.
        var appleText = ""
        if activeAppleSTT {
            if #available(macOS 26.0, *), let session = liveSpeechSession as? AppleSpeechAnalyzerLiveSession {
                appleText = session.consumeUtteranceTranscript()
            } else if let legacy = legacySpeechSession {
                appleText = legacy.consumeUtteranceTranscript(restartLocale: preferences.localeIdentifier)
            }
        }
        let cleanedApple = appleText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. If Apple SpeechAnalyzer is the chosen final STT and produced text, use it immediately.
        if preferences.sttMode == .appleSpeechAnalyzer, !cleanedApple.isEmpty {
            commitUtteranceText(cleanedApple)
            return
        }

        // 2. Whisper Turbo (primary in `.whisperTurbo` mode with French technical prompt, or fallback if Apple STT returned empty)
        guard daemon.capabilities.whisperTurbo, pcmSamples.count >= 3_200 else {
            if !cleanedApple.isEmpty {
                commitUtteranceText(cleanedApple)
                return
            }
            onLiveTranscriptChanged?("")
            refreshIdleListeningPhase()
            return
        }

        phase = .transcribing
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cto-stt-\(UUID().uuidString).wav")
        do {
            try CTOVoiceWAVWriter.writePCM16Mono(pcmSamples, sampleRate: 16_000, to: wavURL)
        } catch {
            if !cleanedApple.isEmpty {
                commitUtteranceText(cleanedApple)
            } else {
                refreshIdleListeningPhase()
            }
            return
        }

        let lang = preferences.localeIdentifier.lowercased().hasPrefix("fr") ? "fr" : "en"
        let initialPrompt = CTOVoiceVocabulary.whisperInitialPrompt(
            language: lang,
            dynamicTerms: dynamicVocabularyTerms,
            customCSV: preferences.customVocabulary
        )
        daemon.transcribe(wavURL: wavURL, language: lang, initialPrompt: initialPrompt) { [weak self] result in
            try? FileManager.default.removeItem(at: wavURL)
            DispatchQueue.main.async {
                guard let self, self.phase.isActive else { return }
                switch result {
                case .success(let text):
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        self.commitUtteranceText(cleaned)
                    } else if !cleanedApple.isEmpty {
                        self.commitUtteranceText(cleanedApple)
                    } else {
                        self.onLiveTranscriptChanged?("")
                        self.refreshIdleListeningPhase()
                    }
                case .failure:
                    if !cleanedApple.isEmpty {
                        self.commitUtteranceText(cleanedApple)
                    } else {
                        self.onLiveTranscriptChanged?("")
                        self.refreshIdleListeningPhase()
                    }
                }
            }
        }
    }

    private func commitUtteranceText(_ text: String) {
        if preferences.reviewMode != .immediate, let onDraft = onDraftReadyForReview {
            onLiveTranscriptChanged?(text)
            refreshIdleListeningPhase()
            onDraft(text, preferences.reviewMode)
            return
        }
        onLiveTranscriptChanged?("")
        phase = .thinking
        onUtteranceReady?(text)
    }

    private func handleAssistantSpeakingChanged(_ speaking: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        vadLock.lock()
        isAssistantSpeaking = speaking
        if !speaking {
            vadMachine.noteAssistantStoppedSpeaking(at: now)
            utterancePCM.removeAll(keepingCapacity: true)
            preRollPCM.removeAll(keepingCapacity: true)
        } else {
            vadMachine.reset()
        }
        vadLock.unlock()
        daemon.resetVAD()

        guard phase.isActive else { return }
        if speaking {
            phase = .assistantSpeaking
        } else {
            refreshIdleListeningPhase()
        }
    }

    private func refreshIdleListeningPhase() {
        guard phase.isActive else { return }
        if isMuted {
            phase = .muted
        } else if isPushToTalkHeld {
            phase = .userSpeaking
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

    private func computeRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<count {
            let v = channelData[i]
            sum += v * v
        }
        return sqrt(sum / Float(count))
    }

    private func convertToPCM16(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        guard let converter = audioConverter else { return nil }
        let ratio = pcm16Format.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: pcm16Format, frameCapacity: capacity) else { return nil }
        var err: NSError?
        var done = false
        let status = converter.convert(to: out, error: &err) { _, outStatus in
            if done {
                outStatus.pointee = .noDataNow
                return nil
            }
            done = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, err == nil, out.frameLength > 0, let data = out.int16ChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
    }
}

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

public enum CTOVoicePushToTalkMode: String, Codable, Equatable, CaseIterable, Sendable {
    case holdToTalk
    case toggle

    public var title: String {
        switch self {
        case .holdToTalk: return "Maintenir appuyé"
        case .toggle: return "Appuyer pour démarrer / arrêter"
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

    public func isEquivalentShortcut(to other: CTOVoiceKeyBinding) -> Bool {
        let significant: NSEvent.ModifierFlags = isModifierOnly
            ? .deviceIndependentFlagsMask
            : [.command, .option, .control, .shift]
        let lhsFlags = NSEvent.ModifierFlags(rawValue: modifierMaskRawValue).intersection(significant)
        let rhsFlags = NSEvent.ModifierFlags(rawValue: other.modifierMaskRawValue).intersection(significant)
        return keyCode == other.keyCode
            && isModifierOnly == other.isModifierOnly
            && lhsFlags == rhsFlags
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
        case .autoGrace: return "Auto 1,2 s (annulable)"
        case .manual: return "Relire avant envoi (↩)"
        case .immediate: return "Envoi immédiat"
        }
    }
}

public enum CTOVoiceVocabulary {
    public static let baseTechnicalTerms: [String] = [
        "Termiable", "Chatable", "CTO", "CTA", "AGY", "Antigravity", "Claude", "Codex",
        "Peekaboo", "MCP", "Silero", "Kokoro", "Whisper",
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
    case natural
    case kokoro
    case appleNative

    public var title: String {
        switch self {
        case .natural: return "Voix naturelle (Qwen3-TTS)"
        case .kokoro: return "Kokoro 82M (légère)"
        case .appleNative: return "Voix native Apple"
        }
    }
}

public struct CTOVoicePreferences: Equatable, Sendable {
    public var triggerMode: CTOVoiceTriggerMode
    public var pushToTalkMode: CTOVoicePushToTalkMode
    public var pushToTalkKey: CTOVoiceKeyBinding
    /// Optional second global shortcut that starts CTO voice dictation in `/goal` mode.
    public var goalPushToTalkKey: CTOVoiceKeyBinding?
    /// A double tap on the Push-to-Talk key dictates hands-free.
    public var doubleTapToLock: Bool
    public var reviewMode: CTOVoiceReviewMode
    public var showFloatingOverlay: Bool
    public var customVocabulary: String
    public var sttMode: CTOVoiceSTTMode
    public var ttsMode: CTOVoiceTTSMode
    public var naturalVoice: String
    public var kokoroVoice: String
    public var speechSpeed: Double
    public var silenceDuration: TimeInterval
    public var localeIdentifier: String

    public init(
        triggerMode: CTOVoiceTriggerMode = .pushToTalk,
        pushToTalkMode: CTOVoicePushToTalkMode = .holdToTalk,
        pushToTalkKey: CTOVoiceKeyBinding = .rightOption,
        goalPushToTalkKey: CTOVoiceKeyBinding? = nil,
        doubleTapToLock: Bool = false,
        reviewMode: CTOVoiceReviewMode = .autoGrace,
        showFloatingOverlay: Bool = true,
        customVocabulary: String = "",
        sttMode: CTOVoiceSTTMode = .whisperTurbo,
        ttsMode: CTOVoiceTTSMode = .natural,
        naturalVoice: String = "claire",
        kokoroVoice: String = "ff_siwis",
        speechSpeed: Double = 1.0,
        silenceDuration: TimeInterval = 1.1,
        localeIdentifier: String = "fr-FR"
    ) {
        self.triggerMode = triggerMode
        self.pushToTalkMode = pushToTalkMode
        self.pushToTalkKey = pushToTalkKey
        self.goalPushToTalkKey = goalPushToTalkKey
        self.doubleTapToLock = doubleTapToLock
        self.reviewMode = reviewMode
        self.showFloatingOverlay = showFloatingOverlay
        self.customVocabulary = customVocabulary
        self.sttMode = sttMode
        self.ttsMode = ttsMode
        self.naturalVoice = naturalVoice
        self.kokoroVoice = kokoroVoice
        self.speechSpeed = speechSpeed
        self.silenceDuration = silenceDuration
        self.localeIdentifier = localeIdentifier
    }

    /// Returns the conflicting shortcut title when `candidate` is already assigned to the other voice shortcut.
    public func shortcutConflict(
        for candidate: CTOVoiceKeyBinding,
        kind: CTOVoiceShortcutKind
    ) -> String? {
        switch kind {
        case .standard:
            if let goal = goalPushToTalkKey, goal.isEquivalentShortcut(to: candidate) {
                return CTOVoiceShortcutKind.goal.title
            }
        case .goal:
            if pushToTalkKey.isEquivalentShortcut(to: candidate) {
                return CTOVoiceShortcutKind.standard.title
            }
        }
        return nil
    }

    public func shortcut(for kind: CTOVoiceShortcutKind) -> CTOVoiceKeyBinding? {
        switch kind {
        case .standard: return pushToTalkKey
        case .goal: return goalPushToTalkKey
        }
    }

    public mutating func setShortcut(_ binding: CTOVoiceKeyBinding?, for kind: CTOVoiceShortcutKind) {
        switch kind {
        case .standard:
            if let binding {
                pushToTalkKey = binding
            }
        case .goal:
            goalPushToTalkKey = binding
        }
    }

    var isFrench: Bool { localeIdentifier.lowercased().hasPrefix("fr") }

    private enum Keys {
        static let prefsVersion = "termia.cto.voice.prefsVersion"
        static let triggerMode = "termia.cto.voice.triggerMode"
        static let pushToTalkMode = "termia.cto.voice.pushToTalkMode"
        static let pushToTalkKey = "termia.cto.voice.pushToTalkKey"
        static let goalPushToTalkKey = "termia.cto.voice.goalPushToTalkKey"
        static let doubleTapToLock = "termia.cto.voice.doubleTapToLock"
        static let reviewMode = "termia.cto.voice.reviewMode"
        static let showFloatingOverlay = "termia.cto.voice.showFloatingOverlay"
        static let customVocabulary = "termia.cto.voice.customVocabulary"
        static let sttMode = "termia.cto.voice.sttMode"
        static let ttsMode = "termia.cto.voice.ttsMode"
        static let naturalVoice = "termia.cto.voice.naturalVoice"
        static let kokoroVoice = "termia.cto.voice.kokoroVoice"
        static let speechSpeed = "termia.cto.voice.speechSpeed"
        static let silenceDuration = "termia.cto.voice.silenceDuration"
        static let locale = "termia.cto.voice.locale"
    }

    private static let currentPrefsVersion = 3

    public static func load(from defaults: UserDefaults = .standard) -> CTOVoicePreferences {
        let storedVersion = defaults.integer(forKey: Keys.prefsVersion)
        let trigger = defaults.string(forKey: Keys.triggerMode).flatMap(CTOVoiceTriggerMode.init(rawValue:)) ?? .pushToTalk
        let pttMode = defaults.string(forKey: Keys.pushToTalkMode).flatMap(CTOVoicePushToTalkMode.init(rawValue:)) ?? .holdToTalk
        let pttKey: CTOVoiceKeyBinding
        if let data = defaults.data(forKey: Keys.pushToTalkKey),
           let decoded = try? JSONDecoder().decode(CTOVoiceKeyBinding.self, from: data) {
            pttKey = decoded
        } else {
            pttKey = .rightOption
        }
        let goalKey: CTOVoiceKeyBinding?
        if let data = defaults.data(forKey: Keys.goalPushToTalkKey),
           let decoded = try? JSONDecoder().decode(CTOVoiceKeyBinding.self, from: data) {
            goalKey = decoded
        } else {
            goalKey = nil
        }
        let review = defaults.string(forKey: Keys.reviewMode).flatMap(CTOVoiceReviewMode.init(rawValue:)) ?? .autoGrace
        var overlay = defaults.object(forKey: Keys.showFloatingOverlay) as? Bool ?? true
        let customVocab = defaults.string(forKey: Keys.customVocabulary) ?? ""
        var stt = defaults.string(forKey: Keys.sttMode).flatMap(CTOVoiceSTTMode.init(rawValue:)) ?? .whisperTurbo
        var tts = defaults.string(forKey: Keys.ttsMode).flatMap(CTOVoiceTTSMode.init(rawValue:)) ?? .natural
        let naturalVoice = defaults.string(forKey: Keys.naturalVoice) ?? "claire"
        var voice = defaults.string(forKey: Keys.kokoroVoice) ?? "ff_siwis"
        var speed = defaults.object(forKey: Keys.speechSpeed) as? Double ?? 1.0
        let silence = defaults.object(forKey: Keys.silenceDuration) as? Double ?? 1.1
        let locale = defaults.string(forKey: Keys.locale) ?? "fr-FR"
        let effectiveLocale = locale.isEmpty ? "fr-FR" : locale

        // One-time migration from v1 builds where `kokoro_voices[:12]` accidentally omitted `ff_siwis`
        // (persisting English `af_alloy`) and defaulted to `appleSpeechAnalyzer`.
        var migrated = false
        if storedVersion < 2 {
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

        // v3 replaces Kokoro, whose only French voice sounds synthetic, with the natural voice.
        if storedVersion < 3, tts == .kokoro {
            tts = .natural
            speed = 1.0
            migrated = true
        }

        let prefs = CTOVoicePreferences(
            triggerMode: trigger,
            pushToTalkMode: pttMode,
            pushToTalkKey: pttKey,
            goalPushToTalkKey: goalKey,
            doubleTapToLock: defaults.bool(forKey: Keys.doubleTapToLock),
            reviewMode: review,
            showFloatingOverlay: overlay,
            customVocabulary: customVocab,
            sttMode: stt,
            ttsMode: tts,
            naturalVoice: naturalVoice,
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
        defaults.set(pushToTalkMode.rawValue, forKey: Keys.pushToTalkMode)
        if let encoded = try? JSONEncoder().encode(pushToTalkKey) {
            defaults.set(encoded, forKey: Keys.pushToTalkKey)
        }
        if let goalPushToTalkKey, let encoded = try? JSONEncoder().encode(goalPushToTalkKey) {
            defaults.set(encoded, forKey: Keys.goalPushToTalkKey)
        } else {
            defaults.removeObject(forKey: Keys.goalPushToTalkKey)
        }
        defaults.set(doubleTapToLock, forKey: Keys.doubleTapToLock)
        defaults.set(reviewMode.rawValue, forKey: Keys.reviewMode)
        defaults.set(showFloatingOverlay, forKey: Keys.showFloatingOverlay)
        defaults.set(customVocabulary, forKey: Keys.customVocabulary)
        defaults.set(sttMode.rawValue, forKey: Keys.sttMode)
        defaults.set(ttsMode.rawValue, forKey: Keys.ttsMode)
        defaults.set(naturalVoice, forKey: Keys.naturalVoice)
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
    public var naturalVoice: Bool = false
    public var naturalVoices: [String] = []
    public var appleSpeechAvailable: Bool = false

    public init(
        daemonConnected: Bool = false,
        sileroVAD: Bool = false,
        kokoro: Bool = false,
        whisperTurbo: Bool = false,
        kokoroVoices: [String] = [],
        naturalVoice: Bool = false,
        naturalVoices: [String] = [],
        appleSpeechAvailable: Bool = false
    ) {
        self.daemonConnected = daemonConnected
        self.sileroVAD = sileroVAD
        self.kokoro = kokoro
        self.whisperTurbo = whisperTurbo
        self.kokoroVoices = kokoroVoices
        self.naturalVoice = naturalVoice
        self.naturalVoices = naturalVoices
        self.appleSpeechAvailable = appleSpeechAvailable
    }
}

public enum CTOVoicePhase: Equatable, Sendable {
    case off
    case starting(String)
    case listening
    case readyToHold(String)
    case readyToToggle(String)
    case userSpeaking
    case dictationLocked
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
        case .readyToToggle(let keyLabel): return "Appuyer sur \(keyLabel) pour parler"
        case .userSpeaking: return "Enregistrement…"
        case .dictationLocked: return "Enregistrement mains libres…"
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

    /// The user spoke over CTO: the sentence has already begun, and there is no echo to wait for.
    public mutating func beginSpeech(at now: TimeInterval) {
        cooldownUntil = 0
        isSpeechActive = true
        speechStartedAt = now
        lastSpeechAt = now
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

// MARK: - Local Voice Daemon Client (Silero VAD + Qwen3-TTS / Kokoro + Whisper Turbo)

public final class CTOVoiceDaemonClient: @unchecked Sendable {
    public var onCapabilitiesChanged: ((CTOVoiceCapabilities) -> Void)?
    public var onVADResult: ((Float, Bool) -> Void)?

    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutReader: StreamingPipeReader?
    private var stderrReader: StreamingPipeReader?
    private struct SpeechRequest {
        let onChunk: @Sendable (Data, Double) -> Void
        let completion: @Sendable (Result<Void, Error>) -> Void
    }
    private var pendingTTS: [String: SpeechRequest] = [:]
    private var pendingTranscribe: [String: (Result<String, Error>) -> Void] = [:]
    private var _capabilities = CTOVoiceCapabilities()
    private let writeQueue = DispatchQueue(label: "com.agentdouble.termia.cto.voice.daemon.write")

    public var capabilities: CTOVoiceCapabilities {
        lock.lock()
        defer { lock.unlock() }
        return _capabilities
    }

    /// The process runs but has not announced its models yet. Requests sent now are answered once it is ready.
    public var isStarting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process?.isRunning == true && !_capabilities.daemonConnected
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

        lock.lock()
        process = proc
        stdinHandle = writeHandle
        stdoutReader = outReader
        stderrReader = errReader
        lock.unlock()
        proc.terminationHandler = { [weak self] ended in
            self?.handleTermination(of: ended)
        }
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
        for request in ttsCallbacks.values { request.completion(.failure(cancelledError)) }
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

    /// Loads dictation and the chosen voice ahead of the first exchange.
    public func warmUp(engine: String, voice: String) {
        sendJSON(["op": "warm", "engine": engine, "voice": voice])
    }

    /// Drops every sentence being generated or waiting; their callbacks are never called.
    public func cancelSpeech() {
        lock.lock()
        pendingTTS.removeAll()
        lock.unlock()
        sendJSON(["op": "tts_cancel"])
    }

    /// Streams 16-bit little-endian mono samples as they are generated.
    public func synthesize(
        text: String,
        engine: String,
        voice: String,
        lang: String = "fr-fr",
        speed: Double = 1.0,
        onChunk: @escaping @Sendable (_ pcm: Data, _ sampleRate: Double) -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        let id = UUID().uuidString
        lock.lock()
        guard process?.isRunning == true else {
            lock.unlock()
            completion(.failure(NSError(domain: "CTOVoiceDaemon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Démon vocal inactif."])))
            return
        }
        pendingTTS[id] = SpeechRequest(onChunk: onChunk, completion: completion)
        lock.unlock()

        sendJSON([
            "op": "tts",
            "id": id,
            "text": text,
            "engine": engine,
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
                naturalVoice: (json["natural_voice"] as? Bool) ?? false,
                naturalVoices: (json["natural_voices"] as? [String]) ?? [],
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

        case "tts_chunk":
            guard let id = json["id"] as? String,
                  let pcm = (json["pcm_b64"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return }
            lock.lock()
            let request = pendingTTS[id]
            lock.unlock()
            request?.onChunk(pcm, (json["sample_rate"] as? Double) ?? 24_000)

        case "tts_done":
            guard let id = json["id"] as? String else { return }
            lock.lock()
            let request = pendingTTS.removeValue(forKey: id)
            lock.unlock()
            request?.completion(.success(()))

        case "tts_error":
            guard let id = json["id"] as? String else { return }
            lock.lock()
            let request = pendingTTS.removeValue(forKey: id)
            lock.unlock()
            let msg = (json["error"] as? String) ?? "Erreur de synthèse vocale."
            request?.completion(.failure(NSError(domain: "CTOVoiceDaemon", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])))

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

    private func handleTermination(of ended: Process) {
        lock.lock()
        // A process replaced by a newer one must not reset its state.
        guard process === ended else {
            lock.unlock()
            return
        }
        let ttsCallbacks = pendingTTS
        let sttCallbacks = pendingTranscribe
        pendingTTS.removeAll()
        pendingTranscribe.removeAll()
        _capabilities.daemonConnected = false
        _capabilities.sileroVAD = false
        _capabilities.kokoro = false
        _capabilities.whisperTurbo = false
        _capabilities.naturalVoice = false
        let caps = _capabilities
        lock.unlock()

        let err = NSError(domain: "CTOVoiceDaemon", code: 5, userInfo: [NSLocalizedDescriptionKey: "Le moteur vocal local s’est arrêté."])
        for request in ttsCallbacks.values { request.completion(.failure(err)) }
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


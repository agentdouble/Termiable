import AppKit
import Foundation

// MARK: - CTO Goal Slash Command Parsing

/// Parses `/goal` prompts sent to CTO while leaving all other `/` commands untouched.
public struct CTOGoalCommand: Equatable, Sendable {
    public let isGoal: Bool
    /// The user's objective text with the leading `/goal` prefix removed when `isGoal` is true.
    public let body: String

    public init(isGoal: Bool, body: String) {
        self.isGoal = isGoal
        self.body = body
    }

    public static func parse(_ rawText: String) -> CTOGoalCommand {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 5 else {
            return CTOGoalCommand(isGoal: false, body: trimmed)
        }
        let headEnd = trimmed.index(trimmed.startIndex, offsetBy: 5)
        guard trimmed[..<headEnd].lowercased() == "/goal" else {
            return CTOGoalCommand(isGoal: false, body: trimmed)
        }
        if headEnd == trimmed.endIndex {
            return CTOGoalCommand(isGoal: true, body: "")
        }
        let nextChar = trimmed[headEnd]
        guard nextChar.isWhitespace else {
            return CTOGoalCommand(isGoal: false, body: trimmed)
        }
        let remainder = trimmed[headEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
        return CTOGoalCommand(isGoal: true, body: remainder)
    }

    /// Formats a raw dictated or typed prompt with `/goal ` without double-prefixing.
    public static func prefixedPrompt(_ rawText: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parsed = parse(trimmed)
        if parsed.isGoal {
            return parsed.body.isEmpty ? "/goal" : "/goal \(parsed.body)"
        }
        return "/goal \(trimmed)"
    }
}

// MARK: - CTO Voice Dictation Intent & Shortcut Kinds

/// Distinguishes standard CTO voice dictation from Goal-mode dictation.
public enum CTOVoiceDictationIntent: String, Codable, Equatable, Sendable {
    case standard
    case goal
}

public enum CTOVoiceShortcutKind: String, CaseIterable, Equatable, Sendable {
    case standard
    case goal

    public var title: String {
        switch self {
        case .standard: return "Dictée CTO"
        case .goal: return "Dictée CTO · Mode Goal"
        }
    }
}

// MARK: - Key / Combination Capture State Machine

/// Pure capture helper for recording either a single modifier key (on release without another key)
/// or any regular key / modifier+key combination (immediately on keyDown).
public struct CTOVoiceKeyCaptureSession: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case none
        case captured(CTOVoiceKeyBinding)
        case cancelled
    }

    private var pendingModifier: CTOVoiceKeyBinding?
    private var sawOtherKeyOrModifier = false

    public init() {}

    public mutating func reset() {
        pendingModifier = nil
        sawOtherKeyOrModifier = false
    }

    public mutating func process(_ event: NSEvent) -> Outcome {
        switch event.type {
        case .flagsChanged:
            return processFlagsChanged(
                keyCode: event.keyCode,
                flags: event.modifierFlags
            )
        case .keyDown:
            if event.keyCode == 53 {
                reset()
                return .cancelled
            }
            pendingModifier = nil
            sawOtherKeyOrModifier = true
            guard let captured = CTOVoiceKeyBinding.capture(from: event) else {
                return .none
            }
            reset()
            return .captured(captured)
        default:
            return .none
        }
    }

    public mutating func processFlagsChanged(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags
    ) -> Outcome {
        guard let info = CTOVoiceKeyBinding.modifierKeyCodes[keyCode] else { return .none }
        let cleanFlags = flags.intersection(.deviceIndependentFlagsMask)
        let isDown = cleanFlags.contains(info.flag)

        if isDown {
            let activeSignificant = cleanFlags.intersection([.command, .option, .control, .shift, .function])
            // Only treat as a candidate standalone modifier if no other modifier is already held.
            if pendingModifier == nil && !sawOtherKeyOrModifier && activeSignificant == info.flag {
                pendingModifier = CTOVoiceKeyBinding(
                    keyCode: keyCode,
                    isModifierOnly: true,
                    modifierMaskRawValue: info.flag.rawValue,
                    displayLabel: info.label
                )
            } else {
                pendingModifier = nil
                sawOtherKeyOrModifier = true
            }
            return .none
        } else {
            defer {
                let remaining = cleanFlags.intersection([.command, .option, .control, .shift, .function])
                if remaining.isEmpty {
                    sawOtherKeyOrModifier = false
                }
            }
            if let pending = pendingModifier, pending.keyCode == keyCode {
                reset()
                return .captured(pending)
            }
            pendingModifier = nil
            return .none
        }
    }
}

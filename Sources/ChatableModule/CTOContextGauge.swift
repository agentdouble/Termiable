import Foundation

/// What the CTO header shows about the active thread's context. Built from the very evaluation that
/// triggers auto-compaction, so the figure on screen is never a second estimate.
/// Mirrored by `Platform/Termiable.Core/Cto/CtoContextGauge.cs`.
public struct CTOContextGauge: Equatable, Sendable {
    public enum Level: Equatable, Sendable {
        case normal
        /// More than 75 % of the effective threshold.
        case warning
        /// More than 90 % of the effective threshold.
        case critical
    }

    /// `nil` until the agent has reported a context load for this thread.
    public let tokens: Int?
    /// Effective trigger; `nil` when auto-compaction is disabled.
    public let threshold: Int?
    public let configuredThreshold: Int
    public let contextWindow: Int?

    public init(evaluation: CTOContextCompaction.Evaluation, configuredThreshold: Int) {
        tokens = evaluation.contextTokens > 0 ? evaluation.contextTokens : nil
        threshold = evaluation.effectiveThreshold
        self.configuredThreshold = CTOContextCompaction.normalizedThreshold(configuredThreshold)
        contextWindow = evaluation.contextWindow
    }

    /// `64k / 170k`; `– / 170k` before the first measure; `64k` when auto-compaction is disabled.
    /// `nil` when there is nothing to say.
    public var text: String? {
        guard let threshold else { return tokens.map(Self.shortCount) }
        return "\(tokens.map(Self.shortCount) ?? "–") / \(Self.shortCount(threshold))"
    }

    /// Share of the effective threshold already used, possibly above 1 just before a compaction.
    public var ratio: Double? {
        guard let tokens, let threshold else { return nil }
        return Double(tokens) / Double(threshold)
    }

    public var level: Level {
        guard let ratio else { return .normal }
        if ratio > 0.9 { return .critical }
        return ratio > 0.75 ? .warning : .normal
    }

    /// Exact figures, for the tooltip and the menu.
    public var details: [String] {
        let load = tokens.map { "Contexte : \(Self.exactCount($0)) tokens" } ?? "Contexte : pas encore mesuré"
        guard let threshold else { return [load, "Compaction automatique désactivée"] }
        var trigger = "Compaction à \(Self.exactCount(threshold)) tokens"
        if threshold < configuredThreshold, let contextWindow {
            let percent = Int((CTOContextCompaction.contextWindowSafetyRatio * 100).rounded())
            trigger += " (\(percent) % de \(Self.shortCount(contextWindow)))"
        }
        return [load, trigger]
    }

    /// Rounds down, so the gauge never reads as full before the compaction actually triggers.
    public static func shortCount(_ count: Int) -> String {
        if count < 1_000 { return "\(count)" }
        if count < 1_000_000 { return "\(count / 1_000)k" }
        let tenths = count / 100_000
        return tenths % 10 == 0 ? "\(tenths / 10)M" : "\(tenths / 10).\(tenths % 10)M"
    }

    /// Digits grouped by a narrow no-break space, whatever the system locale.
    public static func exactCount(_ count: Int) -> String {
        var digits = String(count)
        var index = digits.count - 3
        while index > 0 {
            digits.insert("\u{202F}", at: digits.index(digits.startIndex, offsetBy: index))
            index -= 3
        }
        return digits
    }
}

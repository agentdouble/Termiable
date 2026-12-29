import Foundation

/// The single text shown by the voice overlay, from the most to the least urgent.
enum CTOVoiceOverlayContent: Equatable {
    case none
    case draft
    case transcript(String)
    case status(String)
    case response(String)

    static func resolve(phase: CTOVoicePhase, hasDraft: Bool, transcript: String, response: String) -> Self {
        if hasDraft { return .draft }
        if case .error(let message) = phase { return .status(message) }
        // Keep the floating indicator ultra-compact (animated orange bars only) while recording or transcribing.
        switch phase {
        case .userSpeaking, .dictationLocked, .transcribing:
            return .none
        case .starting(let detail):
            return .status(detail)
        default:
            if !transcript.isEmpty { return .transcript(transcript) }
            return response.isEmpty ? .none : .response(response)
        }
    }

    var maximumLines: Int {
        switch self {
        case .none: return 0
        case .transcript, .status: return 4
        case .response: return 5
        case .draft: return 6
        }
    }
}

/// Sizes and placement of the voice overlay. The panel stays hooked to an anchor: the middle of its
/// text column, and its bottom edge (or its top edge in the upper half of the screen).
struct CTOVoiceOverlayLayout: Equatable {
    static let lineHeight: CGFloat = 16
    static let padding: CGFloat = 6
    static let iconSize: CGFloat = 22
    static let badgeSpacing: CGFloat = 6
    static let textWidth: CGFloat = 280
    static let screenMargin: CGFloat = 8
    static let textX = padding + iconSize + padding

    /// Width of the optional mode badge (e.g. "Goal") shown beside the icon.
    var badgeWidth: CGFloat = 0
    /// Zero when only the icon (and optional badge) is shown.
    var textHeight: CGFloat = 0
    /// Added on the right so that the text never moves when buttons appear.
    var controlsWidth: CGFloat = 0

    var badgeX: CGFloat {
        Self.padding + Self.iconSize + Self.badgeSpacing
    }

    var textOriginX: CGFloat {
        badgeWidth > 0 ? badgeX + badgeWidth + Self.padding : Self.textX
    }

    var baseWidth: CGFloat {
        if textHeight > 0 {
            return textOriginX + Self.textWidth + Self.padding
        }
        if badgeWidth > 0 {
            return badgeX + badgeWidth + Self.padding
        }
        return Self.iconSize + Self.padding * 2
    }

    var size: NSSize {
        NSSize(width: baseWidth + controlsWidth, height: max(Self.lineHeight, textHeight) + Self.padding * 2)
    }

    static func visibleTextHeight(fullHeight: CGFloat, maximumLines: Int) -> CGFloat {
        min(max(lineHeight, ceil(fullHeight)), lineHeight * CGFloat(maximumLines))
    }

    static func growsDownward(from anchor: NSPoint, in screen: NSRect) -> Bool { anchor.y > screen.midY }

    func frame(anchor: NSPoint, in screen: NSRect) -> NSRect {
        let size = size
        let x = anchor.x - baseWidth / 2
        let y = Self.growsDownward(from: anchor, in: screen) ? anchor.y - size.height : anchor.y
        let margin = Self.screenMargin
        return NSRect(
            x: max(screen.minX + margin, min(screen.maxX - margin - size.width, x)),
            y: max(screen.minY + margin, min(screen.maxY - margin - size.height, y)),
            width: size.width, height: size.height
        )
    }

    /// Anchor matching a panel the user has just dragged.
    func anchor(for frame: NSRect, in screen: NSRect) -> NSPoint {
        NSPoint(x: frame.minX + baseWidth / 2, y: frame.midY > screen.midY ? frame.maxY : frame.minY)
    }
}

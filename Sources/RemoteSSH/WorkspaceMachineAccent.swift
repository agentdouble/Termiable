import AppKit
import AppUI

/// Distinct accent palette for remote SSH machines in the dock rail, sidebar, and agent cards.
/// Tuned to contrast sharply against the local workspace's solar-orange accent in both Day and Night modes.
public enum WorkspaceMachineAccent {
    /// Local machine ("Ce Mac") accent color: solar orange, matching the sidebar and rail.
    public static let local: NSColor = WorkspaceTheme.spark

    private static let palette: [NSColor] = [
        WorkspaceTheme.color(0x2DD4BF, day: 0x0D9488), // Teal
        WorkspaceTheme.color(0x60A5FA, day: 0x2563EB), // Cobalt
        WorkspaceTheme.color(0xA78BFA, day: 0x7C3AED), // Violet
        WorkspaceTheme.color(0x4ADE80, day: 0x16A34A), // Emerald
        WorkspaceTheme.color(0xF472B6, day: 0xDB2777), // Rose
        WorkspaceTheme.color(0x38BDF8, day: 0x0284C7), // Sky
    ]

    public static func color(for connectionID: UUID, in connections: [SSHConnection]) -> NSColor {
        color(forConnectionID: connectionID, name: nil, in: connections)
    }

    /// Resolves a stable, harmonious accent color for any machine (local or remote SSH).
    /// - `connectionID == nil` returns the local machine solar-orange accent (`local`).
    /// - Known SSH connections match their index in `connections` (consistent with the rail and sidebar).
    /// - Removed or unresolved SSH connections fall back to a deterministic hash of their name or UUID.
    public static func color(
        forConnectionID connectionID: UUID?,
        name: String? = nil,
        in connections: [SSHConnection]
    ) -> NSColor {
        guard let connectionID else { return local }
        if let index = connections.firstIndex(where: { $0.id == connectionID }) {
            return palette[index % palette.count]
        }
        let cleaned = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let seed = (cleaned?.isEmpty == false ? cleaned! : connectionID.uuidString)
        var hash: UInt64 = 14_695_981_039_346_656_037 // FNV-1a 64-bit
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }

    /// Blends a base surface color subtly toward `accent`, adapting to Day and Night modes.
    public static func tintedSurface(
        base: NSColor,
        accent: NSColor,
        nightFraction: CGFloat,
        dayFraction: CGFloat
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isNight = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let fraction = isNight ? nightFraction : dayFraction
            var resolvedBase = base
            var resolvedAccent = accent
            appearance.performAsCurrentDrawingAppearance {
                resolvedBase = base.usingColorSpace(.sRGB) ?? base
                resolvedAccent = accent.usingColorSpace(.sRGB) ?? accent
            }
            return resolvedBase.blended(withFraction: fraction, of: resolvedAccent) ?? resolvedBase
        }
    }

    /// Returns `accent` with Day/Night-tuned alpha for hairlines, borders, and subtle bars.
    public static func tintedBorder(
        accent: NSColor,
        nightAlpha: CGFloat,
        dayAlpha: CGFloat
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isNight = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let alpha = isNight ? nightAlpha : dayAlpha
            var resolvedAccent = accent
            appearance.performAsCurrentDrawingAppearance {
                resolvedAccent = accent.usingColorSpace(.sRGB) ?? accent
            }
            return resolvedAccent.withAlphaComponent(alpha)
        }
    }

    public static func monogram(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return String([first, second]).uppercased()
        }
        let alnum = trimmed.filter { $0.isLetter || $0.isNumber }
        if alnum.count >= 2 {
            return String(alnum.prefix(2)).uppercased()
        }
        if let first = alnum.first {
            return String(first).uppercased()
        }
        return "SH"
    }
}

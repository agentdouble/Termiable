import AppKit
import AppUI

/// Distinct accent palette for remote SSH machines in the dock rail and sidebar.
/// Tuned to contrast sharply against the local workspace's solar-orange accent in both Day and Night modes.
public enum WorkspaceMachineAccent {
    private static let palette: [NSColor] = [
        WorkspaceTheme.color(0x2DD4BF, day: 0x0D9488), // Teal
        WorkspaceTheme.color(0x60A5FA, day: 0x2563EB), // Cobalt
        WorkspaceTheme.color(0xA78BFA, day: 0x7C3AED), // Violet
        WorkspaceTheme.color(0x4ADE80, day: 0x16A34A), // Emerald
        WorkspaceTheme.color(0xF472B6, day: 0xDB2777), // Rose
        WorkspaceTheme.color(0x38BDF8, day: 0x0284C7), // Sky
    ]

    public static func color(for connectionID: UUID, in connections: [SSHConnection]) -> NSColor {
        let index = connections.firstIndex(where: { $0.id == connectionID }) ?? 0
        return palette[index % palette.count]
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

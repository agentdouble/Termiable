import AppUI
import RemoteSSH
import AppKit
import Foundation

/// Curated per-project card colors tuned for Mimpli's Halftone Night (deep navy ink)
/// and Day (warm cream paper) themes so every card stays highly legible while remaining
/// immediately recognizable by project across columns.
public enum KanbanProjectColor: String, Codable, CaseIterable, Equatable, Sendable {
    case cobalt
    case teal
    case emerald
    case violet
    case rose
    case amber
    case sky
    case coral
    case sage
    case indigo

    public var displayName: String {
        switch self {
        case .cobalt: return "Bleu"
        case .teal: return "Sarcelle"
        case .emerald: return "Émeraude"
        case .violet: return "Violet"
        case .rose: return "Rose"
        case .amber: return "Or"
        case .sky: return "Cyan"
        case .coral: return "Corail"
        case .sage: return "Sauge"
        case .indigo: return "Indigo"
        }
    }

    private var accents: (night: UInt32, day: UInt32) {
        switch self {
        case .cobalt: return (0x6ba6ff, 0x265cb0)
        case .teal: return (0x4fd1c5, 0x15736e)
        case .emerald: return (0x5ecf8a, 0x1f7844)
        case .violet: return (0xb695ff, 0x623eb0)
        case .rose: return (0xf08ab0, 0xa83264)
        case .amber: return (0xe6be5c, 0x946812)
        case .sky: return (0x5ec6f0, 0x176b94)
        case .coral: return (0xeb8d73, 0xab442b)
        case .sage: return (0xa4c966, 0x54701d)
        case .indigo: return (0x8b9cff, 0x3b4eb0)
        }
    }

    public var accent: NSColor {
        Self.dynamic(night: accents.night, day: accents.day)
    }

    public func swatchImage(size: CGFloat = 9) -> NSImage {
        let color = accent
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let inset = rect.insetBy(dx: 0.75, dy: 0.75)
            let path = NSBezierPath(ovalIn: inset)
            color.setFill()
            path.fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Rounded square used in front of project names on the board.
    public func tileImage(size: CGFloat) -> NSImage { Self.tile(accent, size: size) }

    static func tile(_ color: NSColor, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: size / 3, yRadius: size / 3).fill()
            return true
        }
    }

    public static func makeSelectionMenu(
        title: String,
        selected: KanbanProjectColor?,
        target: AnyObject,
        action: Selector,
        representedObject: (KanbanProjectColor?) -> Any?
    ) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.appearance = NSApp?.effectiveAppearance
        let autoItem = menu.addItem(withTitle: "Automatique", action: action, keyEquivalent: "")
        autoItem.target = target
        autoItem.state = selected == nil ? .on : .off
        autoItem.representedObject = representedObject(nil)
        menu.addItem(.separator())
        for color in allCases {
            let item = menu.addItem(withTitle: color.displayName, action: action, keyEquivalent: "")
            item.target = target
            item.state = selected == color ? .on : .off
            item.image = color.swatchImage(size: 10)
            item.representedObject = representedObject(color)
        }
        return menu
    }

    private static func dynamic(night: UInt32, day: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? rgb(night, alpha: alpha)
                : rgb(day, alpha: alpha)
        }
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: alpha
        )
    }
}

/// Resolves deterministic, collision-free (up to palette size) colors per project while honoring
/// explicit user overrides persisted in `kanban.json`.
public struct KanbanProjectPaletteResolver: Equatable {
    private let projects: [KanbanProjectOption]
    private let overrides: [String: KanbanProjectColor]
    private let resolvedByKey: [String: KanbanProjectColor]

    public init(
        projects: [KanbanProjectOption] = [],
        tickets: [KanbanTicket] = [],
        overrides: [String: KanbanProjectColor] = [:]
    ) {
        self.projects = projects
        var normalizedOverrides: [String: KanbanProjectColor] = [:]
        for (rawKey, color) in overrides {
            if let key = Self.normalizeStorageKey(rawKey) {
                normalizedOverrides[key] = color
            }
        }
        self.overrides = normalizedOverrides

        var allKeys = Set<String>()
        for project in projects {
            allKeys.insert(Self.projectKey(for: project))
        }
        for ticket in tickets {
            if let key = Self.canonicalKey(for: ticket, projects: projects) {
                allKeys.insert(key)
            }
        }
        for key in normalizedOverrides.keys {
            allKeys.insert(key)
        }

        var assigned: [String: KanbanProjectColor] = [:]
        var usedColors = Set<KanbanProjectColor>()

        // 1. Apply explicit overrides first so automatic assignments avoid colliding with them.
        for key in allKeys.sorted() {
            if let custom = Self.lookupOverride(forKey: key, projects: projects, overrides: normalizedOverrides) {
                assigned[key] = custom
                usedColors.insert(custom)
            }
        }

        // 2. Deterministically assign remaining projects, probing linearly to avoid collisions
        //    whenever distinct colors remain in the palette.
        let palette = KanbanProjectColor.allCases
        for key in allKeys.sorted() where assigned[key] == nil {
            let preferredIndex = Int(Self.fnv1a64(key) % UInt64(palette.count))
            var chosen = palette[preferredIndex]
            if usedColors.count < palette.count {
                for offset in 0..<palette.count {
                    let candidate = palette[(preferredIndex + offset) % palette.count]
                    if !usedColors.contains(candidate) {
                        chosen = candidate
                        break
                    }
                }
            }
            assigned[key] = chosen
            usedColors.insert(chosen)
        }

        self.resolvedByKey = assigned
    }

    public static func projectKey(for project: KanbanProjectOption) -> String {
        KanbanTicket.standardizedPath(project.path)
    }

    public static func projectKey(forPath path: String) -> String {
        KanbanTicket.standardizedPath(path)
    }

    public static func normalizeStorageKey(_ raw: String) -> String? {
        guard let cleaned = KanbanTicket.cleanedOptional(raw) else { return nil }
        if cleaned.hasPrefix("name:") {
            let suffix = cleaned.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return suffix.isEmpty ? nil : "name:\(suffix)"
        }
        if cleaned.hasPrefix("id:") {
            let suffix = cleaned.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return suffix.isEmpty ? nil : "id:\(suffix)"
        }
        if cleaned.hasPrefix("/") || cleaned.hasPrefix("~") {
            return KanbanTicket.standardizedPath(cleaned)
        }
        return "name:\(cleaned.lowercased())"
    }

    public static func canonicalKey(for ticket: KanbanTicket, projects: [KanbanProjectOption]) -> String? {
        if let projectID = ticket.projectID,
           let match = projects.first(where: { $0.id == projectID }) {
            return projectKey(for: match)
        }
        if let path = ticket.projectPath, !path.isEmpty {
            let normalized = KanbanTicket.standardizedPath(path)
            if let match = projects.first(where: { KanbanTicket.standardizedPath($0.path) == normalized }) {
                return projectKey(for: match)
            }
            return normalized
        }
        if let name = ticket.displayProjectName, !name.isEmpty {
            if let match = projects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                return projectKey(for: match)
            }
            return "name:\(name.lowercased())"
        }
        if let projectID = ticket.projectID {
            return "id:\(projectID.uuidString)"
        }
        return nil
    }

    public func canonicalKey(for ticket: KanbanTicket) -> String? {
        Self.canonicalKey(for: ticket, projects: projects)
    }

    public func color(forKey key: String) -> KanbanProjectColor {
        if let resolved = resolvedByKey[key] {
            return resolved
        }
        if let custom = Self.lookupOverride(forKey: key, projects: projects, overrides: overrides) {
            return custom
        }
        let palette = KanbanProjectColor.allCases
        return palette[Int(Self.fnv1a64(key) % UInt64(palette.count))]
    }

    public func color(for project: KanbanProjectOption) -> KanbanProjectColor {
        color(forKey: Self.projectKey(for: project))
    }

    public func color(for ticket: KanbanTicket) -> KanbanProjectColor? {
        guard let key = canonicalKey(for: ticket) else { return nil }
        return color(forKey: key)
    }

    public func customColor(forKey key: String) -> KanbanProjectColor? {
        Self.lookupOverride(forKey: key, projects: projects, overrides: overrides)
    }

    public func customColor(for project: KanbanProjectOption) -> KanbanProjectColor? {
        customColor(forKey: Self.projectKey(for: project))
    }

    public func customColor(for ticket: KanbanTicket) -> KanbanProjectColor? {
        guard let key = canonicalKey(for: ticket) else { return nil }
        return customColor(forKey: key)
    }

    private static func lookupOverride(
        forKey key: String,
        projects: [KanbanProjectOption],
        overrides: [String: KanbanProjectColor]
    ) -> KanbanProjectColor? {
        if let direct = overrides[key] {
            return direct
        }
        if let match = projects.first(where: { projectKey(for: $0) == key }) {
            if let byName = overrides["name:\(match.name.lowercased())"] {
                return byName
            }
        } else if key.hasPrefix("/") {
            let lastComponent = URL(fileURLWithPath: key).lastPathComponent.lowercased()
            if !lastComponent.isEmpty, let byName = overrides["name:\(lastComponent)"] {
                return byName
            }
        }
        return nil
    }

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }
}

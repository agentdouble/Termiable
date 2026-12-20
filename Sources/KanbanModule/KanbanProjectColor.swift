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

    private struct Spec {
        let nightAccent: UInt32
        let dayAccent: UInt32
        let nightFill: UInt32
        let dayFill: UInt32
        let nightPausedFill: UInt32
        let dayPausedFill: UInt32
        let nightBorder: UInt32
        let dayBorder: UInt32
        let nightLabel: UInt32
        let dayLabel: UInt32
    }

    private var spec: Spec {
        switch self {
        case .cobalt:
            return Spec(
                nightAccent: 0x6ba6ff, dayAccent: 0x265cb0,
                nightFill: 0x152544, dayFill: 0xdce4ee,
                nightPausedFill: 0x121f38, dayPausedFill: 0xe3e6e4,
                nightBorder: 0x2b4b7a, dayBorder: 0xaabed9,
                nightLabel: 0x99c2ff, dayLabel: 0x214e94
            )
        case .teal:
            return Spec(
                nightAccent: 0x4fd1c5, dayAccent: 0x15736e,
                nightFill: 0x102a38, dayFill: 0xd7eae2,
                nightPausedFill: 0x0f2230, dayPausedFill: 0xdfe9de,
                nightBorder: 0x235566, dayBorder: 0x9bc7bd,
                nightLabel: 0x86e0d7, dayLabel: 0x13615d
            )
        case .emerald:
            return Spec(
                nightAccent: 0x5ecf8a, dayAccent: 0x1f7844,
                nightFill: 0x132b34, dayFill: 0xdbe9d5,
                nightPausedFill: 0x10232e, dayPausedFill: 0xe2e8d4,
                nightBorder: 0x28594c, dayBorder: 0xa3c9a4,
                nightLabel: 0x8be0aa, dayLabel: 0x1c653a
            )
        case .violet:
            return Spec(
                nightAccent: 0xb695ff, dayAccent: 0x623eb0,
                nightFill: 0x211e42, dayFill: 0xe5def0,
                nightPausedFill: 0x191a38, dayPausedFill: 0xe8e2e6,
                nightBorder: 0x453b7a, dayBorder: 0xbcb0dc,
                nightLabel: 0xcbb4ff, dayLabel: 0x523394
            )
        case .rose:
            return Spec(
                nightAccent: 0xf08ab0, dayAccent: 0xa83264,
                nightFill: 0x2c1b37, dayFill: 0xf1dce0,
                nightPausedFill: 0x201931, dayPausedFill: 0xefe1db,
                nightBorder: 0x633556, dayBorder: 0xd9aebc,
                nightLabel: 0xf6b0cb, dayLabel: 0x8f2955
            )
        case .amber:
            return Spec(
                nightAccent: 0xe6be5c, dayAccent: 0x946812,
                nightFill: 0x262632, dayFill: 0xf2e6c4,
                nightPausedFill: 0x1c202e, dayPausedFill: 0xeee6cb,
                nightBorder: 0x595136, dayBorder: 0xd6bf86,
                nightLabel: 0xf0d284, dayLabel: 0x7c560e
            )
        case .sky:
            return Spec(
                nightAccent: 0x5ec6f0, dayAccent: 0x176b94,
                nightFill: 0x122840, dayFill: 0xd7e8ee,
                nightPausedFill: 0x102136, dayPausedFill: 0xdfe8e4,
                nightBorder: 0x275478, dayBorder: 0x9ec4d8,
                nightLabel: 0x91d9f7, dayLabel: 0x145a7d
            )
        case .coral:
            return Spec(
                nightAccent: 0xeb8d73, dayAccent: 0xab442b,
                nightFill: 0x2b1f33, dayFill: 0xf2ded2,
                nightPausedFill: 0x1f1c2f, dayPausedFill: 0xefe2d3,
                nightBorder: 0x643e40, dayBorder: 0xdbafa0,
                nightLabel: 0xf4b29f, dayLabel: 0x913822
            )
        case .sage:
            return Spec(
                nightAccent: 0xa4c966, dayAccent: 0x54701d,
                nightFill: 0x1c2a30, dayFill: 0xe4ebd0,
                nightPausedFill: 0x16222c, dayPausedFill: 0xe7ead0,
                nightBorder: 0x41593c, dayBorder: 0xb8c897,
                nightLabel: 0xc0dc8e, dayLabel: 0x455d17
            )
        case .indigo:
            return Spec(
                nightAccent: 0x8b9cff, dayAccent: 0x3b4eb0,
                nightFill: 0x1a2145, dayFill: 0xdfe2f2,
                nightPausedFill: 0x151d3a, dayPausedFill: 0xe5e5e7,
                nightBorder: 0x37427d, dayBorder: 0xb1b8dc,
                nightLabel: 0xb1bdff, dayLabel: 0x314296
            )
        }
    }

    public var accent: NSColor {
        Self.dynamic(night: spec.nightAccent, day: spec.dayAccent)
    }

    public var pausedAccent: NSColor {
        Self.dynamic(night: spec.nightAccent, day: spec.dayAccent, alpha: 0.45)
    }

    public var cardFill: NSColor {
        Self.dynamic(night: spec.nightFill, day: spec.dayFill)
    }

    public var pausedCardFill: NSColor {
        Self.dynamic(night: spec.nightPausedFill, day: spec.dayPausedFill)
    }

    public var cardBorder: NSColor {
        Self.dynamic(night: spec.nightBorder, day: spec.dayBorder)
    }

    public var label: NSColor {
        Self.dynamic(night: spec.nightLabel, day: spec.dayLabel)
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

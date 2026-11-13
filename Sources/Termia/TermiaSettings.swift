import AppKit

struct Shortcut: Codable, Equatable {
    let key: String
    private let flags: UInt

    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: flags) }

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) {
        self.key = key
        flags = modifiers.rawValue
    }

    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.contains(.command),
              let key = event.charactersIgnoringModifiers?.lowercased(),
              key.utf8.count == 1, let byte = key.utf8.first,
              (97...122).contains(byte) || (48...57).contains(byte) else { return nil }
        self.init(key, modifiers)
    }

    var label: String {
        let symbols: [(NSEvent.ModifierFlags, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
        ]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + key.uppercased()
    }
}

enum ShortcutAction: String, CaseIterable {
    case newSession, addProject, newShell, splitRight, splitDown, closePane, showProjects, closeWindow, minimizeWindow
    case agent1, agent2, agent3, agent4, agent5, agent6, agent7, agent8, agent9

    static let agentActions: [ShortcutAction] = [.agent1, .agent2, .agent3, .agent4, .agent5,
                                                .agent6, .agent7, .agent8, .agent9]
    var agentNumber: Int? { Self.agentActions.firstIndex(of: self).map { $0 + 1 } }

    var title: String {
        switch self {
        case .newSession: return "New Session"
        case .addProject: return "New Project"
        case .newShell: return "New Shell Window"
        case .splitRight: return "Split Right"
        case .splitDown: return "Split Down"
        case .closePane: return "Close Pane"
        case .showProjects: return "Show Projects"
        case .closeWindow: return "Close Window"
        case .minimizeWindow: return "Minimize Window"
        case .agent1, .agent2, .agent3, .agent4, .agent5, .agent6, .agent7, .agent8, .agent9:
            return "Agent \(agentNumber!)"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .newSession: return Shortcut("n")
        case .addProject: return Shortcut("o")
        case .newShell: return Shortcut("n", [.command, .shift])
        case .splitRight: return Shortcut("d")
        case .splitDown: return Shortcut("d", [.command, .shift])
        case .closePane: return Shortcut("k", [.command, .shift])
        case .showProjects: return Shortcut("0")
        case .closeWindow: return Shortcut("w")
        case .minimizeWindow: return Shortcut("m")
        case .agent1, .agent2, .agent3, .agent4, .agent5, .agent6, .agent7, .agent8, .agent9:
            return Shortcut(String(agentNumber!))
        }
    }

    var isPaneAction: Bool { self == .splitRight || self == .splitDown || self == .closePane }
}

final class TermiaSettings {
    private let defaults: UserDefaults
    private var shortcuts: [String: Shortcut]
    private static let shortcutKey = "keyboardShortcuts"
    private static let rootKey = "projectsRoot"
    private static let terminalStyleKey = "terminalStyle"
    private static let interfaceAppearanceKey = "interfaceAppearance"
    private static let browserKey = "agentBrowserEnabled"
    let terminalAppearance: TerminalAppearance
    static let defaultRoot = "~/Projects"

    var onShortcutsChanged: (() -> Void)?
    var onProjectsRootChanged: (() -> Void)?
    var onInterfaceAppearanceChanged: ((InterfaceAppearance) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let style = defaults.data(forKey: Self.terminalStyleKey)
            .flatMap { try? JSONDecoder().decode(TerminalStyle.self, from: $0) }
        let mode = InterfaceAppearance(rawValue: defaults.string(forKey: Self.interfaceAppearanceKey) ?? "") ?? .night
        terminalAppearance = TerminalAppearance(style: style ?? TerminalStyle(), interfaceAppearance: mode)
        if let data = defaults.data(forKey: Self.shortcutKey),
           let saved = try? JSONDecoder().decode([String: Shortcut].self, from: data) {
            shortcuts = saved
        } else {
            shortcuts = [:]
        }
    }

    func setTerminalStyle(_ style: TerminalStyle) {
        guard let data = try? JSONEncoder().encode(style) else { return }
        defaults.set(data, forKey: Self.terminalStyleKey)
        terminalAppearance.apply(style)
    }

    var interfaceAppearance: InterfaceAppearance {
        InterfaceAppearance(rawValue: defaults.string(forKey: Self.interfaceAppearanceKey) ?? "") ?? .night
    }

    func setInterfaceAppearance(_ appearance: InterfaceAppearance) {
        defaults.set(appearance.rawValue, forKey: Self.interfaceAppearanceKey)
        terminalAppearance.setInterfaceAppearance(appearance)
        onInterfaceAppearanceChanged?(appearance)
    }

    var agentBrowserEnabled: Bool { defaults.bool(forKey: Self.browserKey) }

    func setAgentBrowserEnabled(_ enabled: Bool) throws {
        try AgentBrowserCoordinator.shared.configure(enabled: enabled)
        defaults.set(enabled, forKey: Self.browserKey)
        NotificationCenter.default.post(name: AgentBrowserCoordinator.changed, object: nil)
    }

    var projectsRoot: String { defaults.string(forKey: Self.rootKey) ?? Self.defaultRoot }

    func setProjectsRoot(_ path: String) throws {
        let url = try ProjectDirectories.root(path)
        defaults.set(url.path, forKey: Self.rootKey)
        onProjectsRootChanged?()
    }

    func shortcut(for action: ShortcutAction) -> Shortcut? {
        if let saved = shortcuts[action.rawValue] { return saved }
        let suggested = action.defaultShortcut
        if action.isPaneAction || action.agentNumber != nil, shortcuts.values.contains(suggested) { return nil }
        return suggested
    }

    /// Returns a label for the action that already uses the combination.
    func conflict(for shortcut: Shortcut, excluding action: ShortcutAction) -> String? {
        if let item = ShortcutAction.allCases.first(where: { $0 != action && self.shortcut(for: $0) == shortcut }) {
            return item.title
        }
        let reserved = ["a": "Select All", "c": "Copy", "h": "Hide", "q": "Quit",
                        "v": "Paste", "x": "Cut", "z": "Undo"]
        if shortcut.modifiers == .command { return reserved[shortcut.key] }
        if shortcut == Shortcut("z", [.command, .shift]) { return "Redo" }
        if shortcut == Shortcut("h", [.command, .option]) { return "Hide Others" }
        return nil
    }

    func setShortcut(_ shortcut: Shortcut, for action: ShortcutAction) {
        shortcuts[action.rawValue] = shortcut
        if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: Self.shortcutKey) }
        onShortcutsChanged?()
    }

    func resetShortcuts() {
        shortcuts.removeAll()
        defaults.removeObject(forKey: Self.shortcutKey)
        onShortcutsChanged?()
    }
}

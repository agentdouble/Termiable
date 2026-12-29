import AppKit

enum ShortcutAction: String, CaseIterable {
    case openCTO, newSession, newTerminal, addProject, newShell, splitRight, splitDown, closePane, showProjects, closeTab, closeWindow, minimizeWindow
    case agent1, agent2, agent3, agent4, agent5, agent6, agent7, agent8, agent9

    static let agentActions: [ShortcutAction] = [.agent1, .agent2, .agent3, .agent4, .agent5,
                                                .agent6, .agent7, .agent8, .agent9]
    var agentNumber: Int? { Self.agentActions.firstIndex(of: self).map { $0 + 1 } }

    var title: String {
        switch self {
        case .openCTO: return "Parler à CTO"
        case .newSession: return "Nouvelle session"
        case .newTerminal: return "Nouveau terminal"
        case .addProject: return "Nouveau projet"
        case .newShell: return "Nouvelle fenêtre shell"
        case .splitRight: return "Diviser à droite"
        case .splitDown: return "Diviser en bas"
        case .closePane: return "Fermer le panneau"
        case .showProjects: return "Afficher les projets"
        case .closeTab: return "Fermer l’onglet"
        case .closeWindow: return "Fermer la fenêtre"
        case .minimizeWindow: return "Réduire la fenêtre"
        case .agent1, .agent2, .agent3, .agent4, .agent5, .agent6, .agent7, .agent8, .agent9:
            return "Agent \(agentNumber!)"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .openCTO: return Shortcut("j")
        case .newSession: return Shortcut("n")
        case .newTerminal: return Shortcut("t")
        case .addProject: return Shortcut("o")
        case .newShell: return Shortcut("n", [.command, .shift])
        case .splitRight: return Shortcut("d")
        case .splitDown: return Shortcut("d", [.command, .shift])
        case .closePane: return Shortcut("k", [.command, .shift])
        case .showProjects: return Shortcut("0")
        case .closeTab: return Shortcut("w")
        case .closeWindow: return Shortcut("w", [.command, .shift])
        case .minimizeWindow: return Shortcut("m")
        case .agent1, .agent2, .agent3, .agent4, .agent5, .agent6, .agent7, .agent8, .agent9:
            return Shortcut(String(agentNumber!))
        }
    }

    var isPaneAction: Bool { self == .splitRight || self == .splitDown || self == .closePane }
    var yieldsToSavedShortcut: Bool { isPaneAction || agentNumber != nil || self == .newTerminal || self == .closeTab }
}

final class TermiaSettings: AgentBrowserSettingsControlling, TerminalStyleSettingsControlling {
    private let defaults: UserDefaults
    private var shortcuts: [String: Shortcut]
    private static let shortcutKey = "keyboardShortcuts"
    private static let rootKey = "projectsRoot"
    private static let lastProjectParentKey = "lastProjectParentDirectory"
    private static let terminalStyleKey = "terminalStyle"
    private static let interfaceAppearanceKey = "interfaceAppearance"
    private static let browserKey = "agentBrowserEnabled"
    let terminalAppearance: TerminalAppearance
    static let defaultRoot = "~/Projects"

    var onShortcutsChanged: (() -> Void)?
    var onCTOVoicePreferencesChanged: ((CTOVoicePreferences) -> Void)?
    var onSidebarPreferencesChanged: ((SidebarPreferences) -> Void)?
    var onCTONotificationPreferencesChanged: ((CTONotificationPreferences) -> Void)?
    var onProjectsRootChanged: (() -> Void)?
    var onInterfaceAppearanceChanged: ((InterfaceAppearance) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let style = defaults.data(forKey: Self.terminalStyleKey)
            .flatMap { try? JSONDecoder().decode(TerminalStyle.self, from: $0) }
        let mode = Self.interfaceAppearance(in: defaults)
        let scheme = mode.overrideScheme ?? InterfaceColorScheme(appearance: NSApp?.effectiveAppearance)
        terminalAppearance = TerminalAppearance(style: style ?? TerminalStyle(), interfaceAppearance: scheme)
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
        Self.interfaceAppearance(in: defaults)
    }

    func setInterfaceAppearance(_ appearance: InterfaceAppearance) {
        defaults.set(appearance.rawValue, forKey: Self.interfaceAppearanceKey)
        onInterfaceAppearanceChanged?(appearance)
    }

    private static func interfaceAppearance(in defaults: UserDefaults) -> InterfaceAppearance {
        defaults.string(forKey: interfaceAppearanceKey).flatMap(InterfaceAppearance.init(rawValue:)) ?? .system
    }

    var sidebarCollapsed: Bool {
        get { defaults.bool(forKey: "sidebarCollapsed") }
        set { defaults.set(newValue, forKey: "sidebarCollapsed") }
    }

    var sidebarWidth: CGFloat {
        get {
            guard let width = defaults.object(forKey: "sidebarWidth") as? Double, width.isFinite else {
                return SidebarLayout.defaultWidth
            }
            return min(max(width, SidebarLayout.minimumWidth), SidebarLayout.maximumWidth)
        }
        set { defaults.set(Double(newValue), forKey: "sidebarWidth") }
    }

    var sidebarPreferences: SidebarPreferences {
        get { SidebarPreferences(defaults: defaults) }
        set {
            guard newValue != sidebarPreferences else { return }
            newValue.save(to: defaults)
            onSidebarPreferencesChanged?(newValue)
        }
    }

    var ctoNotificationPreferences: CTONotificationPreferences {
        get { CTONotificationPreferences(defaults: defaults) }
        set {
            guard newValue != ctoNotificationPreferences else { return }
            newValue.save(to: defaults)
            onCTONotificationPreferencesChanged?(newValue)
        }
    }

    var ctoVoicePreferences: CTOVoicePreferences {
        get { CTOVoicePreferences.load(from: defaults) }
        set {
            guard newValue != ctoVoicePreferences else { return }
            newValue.save(to: defaults)
            onCTOVoicePreferencesChanged?(newValue)
        }
    }

    func voiceShortcut(for kind: CTOVoiceShortcutKind) -> CTOVoiceKeyBinding? {
        ctoVoicePreferences.shortcut(for: kind)
    }

    func voiceShortcutConflict(for candidate: CTOVoiceKeyBinding, kind: CTOVoiceShortcutKind) -> String? {
        if let voiceConflict = ctoVoicePreferences.shortcutConflict(for: candidate, kind: kind) {
            return voiceConflict
        }
        if !candidate.isModifierOnly, let appShortcut = Self.equivalentAppShortcut(for: candidate) {
            if let item = ShortcutAction.allCases.first(where: { self.shortcut(for: $0) == appShortcut }) {
                return item.title
            }
            if let reserved = Self.reservedSystemShortcutTitle(for: appShortcut) {
                return reserved
            }
        }
        return nil
    }

    func setVoiceShortcut(_ binding: CTOVoiceKeyBinding?, for kind: CTOVoiceShortcutKind) {
        var updated = ctoVoicePreferences
        updated.setShortcut(binding, for: kind)
        ctoVoicePreferences = updated
    }

    var sidebarAgentsCollapsed: Bool {
        get { defaults.bool(forKey: "sidebarAgentsCollapsed") }
        set { defaults.set(newValue, forKey: "sidebarAgentsCollapsed") }
    }

    var sidebarAgentsHeight: CGFloat {
        get {
            let stored = defaults.double(forKey: "sidebarAgentsHeight")
            return stored > 0 ? CGFloat(stored) : 200
        }
        set { defaults.set(Double(newValue), forKey: "sidebarAgentsHeight") }
    }

    var ctoCollapsedMachineKeys: Set<String> {
        get { Set(defaults.stringArray(forKey: "ctoCollapsedMachineKeys") ?? []) }
        set { defaults.set(newValue.sorted(), forKey: "ctoCollapsedMachineKeys") }
    }

    var agentBrowserEnabled: Bool { defaults.bool(forKey: Self.browserKey) }

    func setAgentBrowserEnabled(_ enabled: Bool) throws {
        try AgentBrowserCoordinator.shared.configure(enabled: enabled)
        defaults.set(enabled, forKey: Self.browserKey)
        NotificationCenter.default.post(name: AgentBrowserCoordinator.changed, object: nil)
    }

    var projectsRoot: String { defaults.string(forKey: Self.rootKey) ?? Self.defaultRoot }

    var lastProjectParentDirectory: String {
        get { defaults.string(forKey: Self.lastProjectParentKey) ?? projectsRoot }
        set { defaults.set(newValue, forKey: Self.lastProjectParentKey) }
    }

    func setProjectsRoot(_ path: String) throws {
        let url = try ProjectDirectories.root(path)
        defaults.set(url.path, forKey: Self.rootKey)
        onProjectsRootChanged?()
    }

    func shortcut(for action: ShortcutAction) -> Shortcut? {
        if let saved = shortcuts[action.rawValue] { return saved }
        let suggested = action.defaultShortcut
        if action.yieldsToSavedShortcut, shortcuts.values.contains(suggested) { return nil }
        return suggested
    }

    /// Returns a label for the action that already uses the combination.
    func conflict(for shortcut: Shortcut, excluding action: ShortcutAction) -> String? {
        if let item = ShortcutAction.allCases.first(where: { $0 != action && self.shortcut(for: $0) == shortcut }) {
            return item.title
        }
        if let reserved = Self.reservedSystemShortcutTitle(for: shortcut) {
            return reserved
        }
        for kind in CTOVoiceShortcutKind.allCases {
            if let voice = voiceShortcut(for: kind),
               !voice.isModifierOnly,
               Self.equivalentAppShortcut(for: voice) == shortcut {
                return kind.title
            }
        }
        return nil
    }

    private static func reservedSystemShortcutTitle(for shortcut: Shortcut) -> String? {
        let reserved = ["a": "Tout sélectionner", "c": "Copier", "h": "Masquer", "q": "Quitter",
                        "v": "Coller", "x": "Couper", "z": "Annuler"]
        if shortcut.modifiers == .command { return reserved[shortcut.key] }
        if shortcut == Shortcut("z", [.command, .shift]) { return "Rétablir" }
        if shortcut == Shortcut("h", [.command, .option]) { return "Masquer les autres" }
        return nil
    }

    private static func equivalentAppShortcut(for binding: CTOVoiceKeyBinding) -> Shortcut? {
        guard !binding.isModifierOnly else { return nil }
        let modifiers = NSEvent.ModifierFlags(rawValue: binding.modifierMaskRawValue)
            .intersection([.command, .control, .option, .shift])
        guard modifiers.contains(.command) else { return nil }
        let suffix = binding.displayLabel.split(separator: " ").last.map(String.init)?.lowercased() ?? ""
        guard suffix.utf8.count == 1, let byte = suffix.utf8.first,
              (97...122).contains(byte) || (48...57).contains(byte) else { return nil }
        return Shortcut(suffix, modifiers)
    }

    func setShortcut(_ shortcut: Shortcut, for action: ShortcutAction) {
        shortcuts[action.rawValue] = shortcut
        if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: Self.shortcutKey) }
        onShortcutsChanged?()
    }

    func resetShortcuts() {
        shortcuts.removeAll()
        defaults.removeObject(forKey: Self.shortcutKey)
        var voice = ctoVoicePreferences
        voice.pushToTalkKey = .rightOption
        voice.goalPushToTalkKey = nil
        ctoVoicePreferences = voice
        onShortcutsChanged?()
    }
}

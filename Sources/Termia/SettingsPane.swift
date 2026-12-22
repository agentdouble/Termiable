import Foundation

/// The pages of the settings, in navigation order.
enum SettingsPane: String, CaseIterable {
    case general, appearance, sidebar, shortcuts, connections, agents, softwareFactory

    var title: String {
        switch self {
        case .general: return "Général"
        case .appearance: return "Apparence"
        case .sidebar: return "Barre latérale"
        case .shortcuts: return "Raccourcis"
        case .connections: return "Connexions"
        case .agents: return "Agents"
        case .softwareFactory: return "SoftwareFactory"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .appearance: return "circle.lefthalf.filled"
        case .sidebar: return "sidebar.left"
        case .shortcuts: return "keyboard"
        case .connections: return "server.rack"
        case .agents: return "sparkles"
        case .softwareFactory: return "cpu"
        }
    }

    /// The app's own look comes first, then the machines and agents it talks to.
    var startsGroup: Bool { self == .connections }
}

/// Every setting that the search field can find, with the page that holds it.
struct SettingsSearchEntry: Equatable {
    let label: String
    let pane: SettingsPane

    static let all: [SettingsSearchEntry] = [
        .init(label: "Dossier des projets", pane: .general),
        .init(label: "Projets archivés", pane: .general),
        .init(label: "Worktrees archivés", pane: .general),
        .init(label: "Interface : Système, Jour ou Nuit", pane: .appearance),
        .init(label: "Thème et couleurs du terminal", pane: .appearance),
        .init(label: "Espacement des lignes", pane: .sidebar),
        .init(label: "Afficher les agents en cours", pane: .sidebar),
        .init(label: "Afficher les quotas des agents", pane: .sidebar),
        .init(label: "Compter les sessions des projets repliés", pane: .sidebar),
        .init(label: "Connexions SSH", pane: .connections),
        .init(label: "Autoriser les agents à utiliser Chrome", pane: .agents),
        .init(label: "Machine SoftwareFactory", pane: .softwareFactory),
        .init(label: "Rôles IA", pane: .softwareFactory),
        .init(label: "Tâches en parallèle", pane: .softwareFactory),
        .init(label: "Max par projet", pane: .softwareFactory),
        .init(label: "Workers par tâche", pane: .softwareFactory),
        .init(label: "Débloqueurs en parallèle", pane: .softwareFactory),
        .init(label: "Idées automatiques", pane: .softwareFactory),
    ] + ShortcutAction.allCases.map { .init(label: $0.title, pane: .shortcuts) }

    /// Ignores case and accents, so « theme » finds « Thème ». Every word has to match.
    static func matching(_ query: String) -> [SettingsSearchEntry] {
        func folded(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
        }
        let words = folded(query).split(separator: " ")
        guard !words.isEmpty else { return [] }
        return all.filter { entry in
            let text = folded("\(entry.label) \(entry.pane.title)")
            return words.allSatisfy { text.contains($0) }
        }
    }
}

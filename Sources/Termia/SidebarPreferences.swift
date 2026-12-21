import Foundation

/// Display choices for the project column and the rail, saved as soon as they change.
struct SidebarPreferences: Equatable {
    var isCompact = false
    var showsAgents = true
    var showsUsage = true
    var countsCollapsedSessions = true

    var rowHeight: CGFloat { isCompact ? 24 : 30 }

    init() {}

    init(defaults: UserDefaults) {
        func flag(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
        isCompact = flag("sidebarCompactRows", false)
        showsAgents = flag("sidebarShowsAgents", true)
        showsUsage = flag("sidebarShowsUsage", true)
        countsCollapsedSessions = flag("sidebarCountsCollapsedSessions", true)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(isCompact, forKey: "sidebarCompactRows")
        defaults.set(showsAgents, forKey: "sidebarShowsAgents")
        defaults.set(showsUsage, forKey: "sidebarShowsUsage")
        defaults.set(countsCollapsedSessions, forKey: "sidebarCountsCollapsedSessions")
    }
}

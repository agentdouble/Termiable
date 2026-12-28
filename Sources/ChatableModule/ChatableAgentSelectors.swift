import AgentsCore
import AppKit

/// Fills the agent, model and effort menus shared by the Chatable header and the CTO worker settings.
/// Every item carries its raw value; an empty one means "agent's own default".
enum ChatableAgentSelectors {
    static func populateAgents(_ popup: NSPopUpButton, leading: (title: String, value: String)? = nil, selected: String) {
        popup.removeAllItems()
        if let leading { add(leading.title, value: leading.value, to: popup) }
        for agent in CTOWorkerSettings.selectableAgents {
            add(agent.title, value: agent.rawValue, to: popup)
            popup.lastItem?.image = icon(for: agent)
        }
        select(selected, in: popup)
    }

    static func populateModels(_ popup: NSPopUpButton, snapshot: ChatableAgentConfigSnapshot?, selected: String?) {
        let configured = snapshot?.configuredModel
        popup.removeAllItems()
        add(configured ?? "Modèle par défaut", value: "", to: popup)
        var addedIDs = Set<String>()
        for option in snapshot?.availableModels ?? [] {
            if let configured, matches(option.id, configured) || matches(option.label, configured) { continue }
            guard addedIDs.insert(option.id.lowercased()).inserted else { continue }
            add(option.label, value: option.id, to: popup)
        }
        if let selected, index(of: selected, in: popup) == nil {
            add(selected, value: selected, to: popup)
        }
        select(selected, in: popup)
    }

    static func populateEfforts(
        _ popup: NSPopUpButton,
        agent: SessionAgent,
        snapshot: ChatableAgentConfigSnapshot?,
        selected: String?
    ) {
        let configured = snapshot?.configuredEffort
        popup.removeAllItems()
        add(configured.map(displayEffort) ?? "Effort défaut", value: "", to: popup)
        for level in snapshot?.availableEfforts ?? ChatableAgentConfigResolver.defaultEfforts(for: agent) {
            if let configured, matches(configured, level) { continue }
            add(displayEffort(level), value: level, to: popup)
        }
        select(selected, in: popup)
    }

    static func populate(_ popup: NSPopUpButton, choices: [(title: String, value: String)], selected: String?) {
        popup.removeAllItems()
        for choice in choices { add(choice.title, value: choice.value, to: popup) }
        select(selected, in: popup)
    }

    static func displayEffort(_ raw: String) -> String {
        switch raw.lowercased() {
        case "none": return "Aucun"
        case "minimal": return "Minimal"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        case "ultra": return "Ultra"
        case "persistent": return "Persistent"
        default: return raw
        }
    }

    static func icon(for agent: SessionAgent) -> NSImage? {
        guard let url = Bundle.main.url(forResource: agent.rawValue, withExtension: "pdf", subdirectory: "AgentIcons"),
              let image = NSImage(contentsOf: url) else { return nil }
        let sized = image.copy() as? NSImage ?? image
        sized.size = NSSize(width: 13, height: 13)
        sized.isTemplate = (agent == .codex || agent == .agy)
        return sized
    }

    private static func add(_ title: String, value: String, to popup: NSPopUpButton) {
        // Through the menu: `addItem(withTitle:)` drops an earlier item bearing the same title.
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = value
        popup.menu?.addItem(item)
    }

    private static func select(_ value: String?, in popup: NSPopUpButton) {
        popup.selectItem(at: value.flatMap { index(of: $0, in: popup) } ?? 0)
    }

    private static func index(of value: String, in popup: NSPopUpButton) -> Int? {
        popup.itemArray.firstIndex { ($0.representedObject as? String).map { matches($0, value) } == true }
    }

    private static func matches(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }
}

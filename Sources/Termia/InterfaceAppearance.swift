import AppKit

enum InterfaceAppearance: String {
    case day, night

    static func apply(_ mode: InterfaceAppearance) {
        NSApp.appearance = NSAppearance(named: mode == .day ? .aqua : .darkAqua)
        WorkspaceTheme.refresh()
    }
}

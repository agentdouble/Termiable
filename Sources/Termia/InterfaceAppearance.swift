import AppKit

enum InterfaceAppearance: String, CaseIterable {
    case system, day, night

    var option: (title: String, symbol: String?) {
        switch self {
        case .system: return ("System", "desktopcomputer")
        case .day: return ("Day", "sun.max")
        case .night: return ("Night", "moon")
        }
    }

    var overrideScheme: InterfaceColorScheme? {
        switch self {
        case .system: return nil
        case .day: return .day
        case .night: return .night
        }
    }
}

enum InterfaceColorScheme {
    case day, night

    init(appearance: NSAppearance?) {
        self = appearance?.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .day : .night
    }

    var nativeAppearance: NSAppearance? {
        NSAppearance(named: self == .day ? .aqua : .darkAqua)
    }
}

final class InterfaceAppearanceController {
    private let observation: NSKeyValueObservation

    init(settings: TermiaSettings) {
        NSApp.appearance = settings.interfaceAppearance.overrideScheme?.nativeAppearance
        observation = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak settings] app, _ in
            settings?.terminalAppearance.setInterfaceAppearance(InterfaceColorScheme(appearance: app.effectiveAppearance))
            WorkspaceTheme.refresh()
        }
        settings.onInterfaceAppearanceChanged = { NSApp.appearance = $0.overrideScheme?.nativeAppearance }
    }
}

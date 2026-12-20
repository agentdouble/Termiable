import AppKit

public enum InterfaceAppearance: String, CaseIterable, Sendable {
    case system, day, night

    public var option: (title: String, symbol: String?) {
        switch self {
        case .system: return ("System", "desktopcomputer")
        case .day: return ("Day", "sun.max")
        case .night: return ("Night", "moon")
        }
    }

    public var overrideScheme: InterfaceColorScheme? {
        switch self {
        case .system: return nil
        case .day: return .day
        case .night: return .night
        }
    }
}

public enum InterfaceColorScheme: Sendable {
    case day, night

    public init(appearance: NSAppearance?) {
        self = appearance?.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .day : .night
    }

    public var nativeAppearance: NSAppearance? {
        NSAppearance(named: self == .day ? .aqua : .darkAqua)
    }
}

import AppKit

public enum InterfaceAppearance: String, CaseIterable, Sendable {
    case system, day, night

    public var title: String {
        switch self {
        case .system: return "Système"
        case .day: return "Jour"
        case .night: return "Nuit"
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

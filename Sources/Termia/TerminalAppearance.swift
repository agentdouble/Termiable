import AppKit

enum TerminalTheme: String, Codable, CaseIterable {
    case termia, midnight, forest, amber, paper, custom

    var title: String {
        switch self {
        case .termia: return "Mimpli"
        case .midnight: return "Midnight"
        case .forest: return "Forest"
        case .amber: return "Amber"
        case .paper: return "Paper"
        case .custom: return "Custom"
        }
    }

    var colors: TerminalThemeColors {
        switch self {
        case .termia, .custom: return .init(background: SunArt.brown, text: 0xeadfcb, selection: 0x6e5533)
        case .midnight: return .init(background: 0x101525, text: 0xdde7ff, selection: 0x344b76)
        case .forest: return .init(background: 0x101e17, text: 0xd8f3de, selection: 0x315943)
        case .amber: return .init(background: 0x1b140f, text: 0xffcb82, selection: 0x593c20)
        case .paper: return .init(background: 0xf8f4e9, text: 0x2b2926, selection: 0xd6e2ef)
        }
    }
}

extension TerminalTheme {
    /// The Mimpli theme by day: brown ink on the sun's cream. By night it is the print itself.
    static let dayColors = TerminalThemeColors(background: 0xece3d3, text: 0x3a2a13, selection: 0xd6c6a8)
}

struct TerminalThemeColors: Codable, Equatable {
    var background: UInt32
    var text: UInt32
    var selection: UInt32

    var hasLightBackground: Bool {
        let red = (background >> 16) & 0xff
        let green = (background >> 8) & 0xff
        let blue = background & 0xff
        return 299 * red + 587 * green + 114 * blue >= 150_000
    }
}

struct TerminalStyle: Codable, Equatable {
    var theme: TerminalTheme = .termia
    var customColors: TerminalThemeColors?
    var colors: TerminalThemeColors { theme == .custom ? customColors ?? theme.colors : theme.colors }

    func colors(for appearance: InterfaceAppearance) -> TerminalThemeColors {
        theme == .termia && appearance == .day ? TerminalTheme.dayColors : colors
    }

    /// The Mimpli theme carries its own ANSI colors and a sun-colored cursor; other themes keep the defaults.
    func palette(for appearance: InterfaceAppearance) -> TerminalPalette {
        let colors = colors(for: appearance)
        guard theme == .termia else { return TerminalPalette(colors: colors) }
        return appearance == .day
            ? TerminalPalette(colors: colors, ansi: TerminalPalette.paperANSI, cursor: TerminalPalette.paperCursor)
            : TerminalPalette(colors: colors, ansi: TerminalPalette.groundANSI, cursor: TerminalPalette.groundCursor)
    }
}

/// Shares the active palette across panes. The preview uses its own instance.
final class TerminalAppearance {
    private let views = NSHashTable<TerminalView>.weakObjects()
    private(set) var style: TerminalStyle
    private(set) var palette: TerminalPalette
    private var interfaceAppearance: InterfaceAppearance

    init(style: TerminalStyle = TerminalStyle(), interfaceAppearance: InterfaceAppearance = .night) {
        self.style = style
        self.interfaceAppearance = interfaceAppearance
        palette = style.palette(for: interfaceAppearance)
    }

    func attach(_ view: TerminalView) {
        views.add(view)
    }

    func apply(_ style: TerminalStyle) {
        guard style != self.style else { return }
        self.style = style
        refreshPalette()
    }

    func setInterfaceAppearance(_ appearance: InterfaceAppearance) {
        guard interfaceAppearance != appearance else { return }
        interfaceAppearance = appearance
        refreshPalette()
    }

    private func refreshPalette() {
        palette = style.palette(for: interfaceAppearance)
        for view in views.allObjects { view.needsDisplay = true }
    }
}

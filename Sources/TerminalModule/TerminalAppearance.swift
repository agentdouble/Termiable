import AppUI
import AgentsCore
import AppKit

public enum TerminalTheme: String, Codable, CaseIterable, Sendable {
    case termia, midnight, forest, amber, paper, custom

    public var title: String {
        switch self {
        case .termia: return "Termiable"
        case .midnight: return "Midnight"
        case .forest: return "Forest"
        case .amber: return "Amber"
        case .paper: return "Paper"
        case .custom: return "Personnalisé"
        }
    }

    public var colors: TerminalThemeColors {
        switch self {
        case .termia, .custom: return .init(background: 0x101013, text: 0xfafaf4, selection: 0x3a2418)
        case .midnight: return .init(background: 0x101525, text: 0xdde7ff, selection: 0x344b76)
        case .forest: return .init(background: 0x101e17, text: 0xd8f3de, selection: 0x315943)
        case .amber: return .init(background: 0x1b140f, text: 0xffcb82, selection: 0x593c20)
        case .paper: return .init(background: 0xf8f4e9, text: 0x2b2926, selection: 0xd6e2ef)
        }
    }
}

public extension TerminalTheme {
    /// The Mimpli theme by day: carbon ink on warm alabaster paper.
    static let dayColors = TerminalThemeColors(background: 0xfbfbf8, text: 0x18181b, selection: 0xfce4d6)
}

public struct TerminalThemeColors: Codable, Equatable, Sendable {
    public var background: UInt32
    public var text: UInt32
    public var selection: UInt32

    public init(background: UInt32, text: UInt32, selection: UInt32) {
        self.background = background
        self.text = text
        self.selection = selection
    }

    public var hasLightBackground: Bool {
        let red = (background >> 16) & 0xff
        let green = (background >> 8) & 0xff
        let blue = background & 0xff
        return 299 * red + 587 * green + 114 * blue >= 150_000
    }
}

public struct TerminalStyle: Codable, Equatable, Sendable {
    public var theme: TerminalTheme
    public var customColors: TerminalThemeColors?

    public init(theme: TerminalTheme = .termia, customColors: TerminalThemeColors? = nil) {
        self.theme = theme
        self.customColors = customColors
    }
    public var colors: TerminalThemeColors { theme == .custom ? customColors ?? theme.colors : theme.colors }

    public func colors(for appearance: InterfaceColorScheme) -> TerminalThemeColors {
        theme == .termia && appearance == .day ? TerminalTheme.dayColors : colors
    }

    /// The Mimpli theme carries its own ANSI colors and a printed cursor; other themes keep the defaults.
    public func palette(for appearance: InterfaceColorScheme) -> TerminalPalette {
        let colors = colors(for: appearance)
        guard theme == .termia else { return TerminalPalette(colors: colors) }
        return appearance == .day
            ? TerminalPalette(colors: colors, ansi: TerminalPalette.paperInkANSI, cursor: TerminalPalette.paperCursor)
            : TerminalPalette(colors: colors, ansi: TerminalPalette.inkANSI, cursor: TerminalPalette.inkCursor)
    }
}

/// Shares the active palette across panes. The preview uses its own instance.
public final class TerminalAppearance {
    private let views = NSHashTable<TerminalView>.weakObjects()
    public private(set) var style: TerminalStyle
    public private(set) var palette: TerminalPalette
    private var interfaceAppearance: InterfaceColorScheme

    public init(style: TerminalStyle = TerminalStyle(), interfaceAppearance: InterfaceColorScheme = .night) {
        self.style = style
        self.interfaceAppearance = interfaceAppearance
        palette = style.palette(for: interfaceAppearance)
    }

    public func attach(_ view: TerminalView) {
        views.add(view)
    }

    public func apply(_ style: TerminalStyle) {
        guard style != self.style else { return }
        self.style = style
        refreshPalette()
    }

    public func setInterfaceAppearance(_ appearance: InterfaceColorScheme) {
        guard interfaceAppearance != appearance else { return }
        interfaceAppearance = appearance
        refreshPalette()
    }

    private func refreshPalette() {
        palette = style.palette(for: interfaceAppearance)
        for view in views.allObjects { view.paletteDidChange(palette) }
    }
}

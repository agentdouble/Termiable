import AgentsCore
import AppKit
import AppUI
import TerminalCore

public protocol TerminalStyleSettingsControlling: AnyObject {
    var terminalAppearance: TerminalAppearance { get }
    func setTerminalStyle(_ style: TerminalStyle)
}

/// The terminal's theme, its custom colors and a live preview. Choices apply at once.
public final class TerminalStyleSettingsView: NSView {
    private let settings: TerminalStyleSettingsControlling
    private let previewAppearance = TerminalAppearance()
    private let preview: TerminalView
    let themes = TerminalThemeGrid()
    private let colorRow = NSStackView()
    private let colorFields: [(label: String, key: WritableKeyPath<TerminalThemeColors, UInt32>, well: NSColorWell)] = [
        ("Fond", \.background, NSColorWell()),
        ("Texte", \.text, NSColorWell()),
        ("Sélection", \.selection, NSColorWell()),
    ]
    private var style: TerminalStyle { settings.terminalAppearance.style }

    public init(settings: TerminalStyleSettingsControlling) {
        self.settings = settings
        preview = TerminalView(terminal: Terminal(), appearance: previewAppearance, interactive: false)
        super.init(frame: .zero)

        themes.onSelect = { [weak self] theme in self?.choose(theme) }
        colorRow.spacing = 22
        for (label, _, well) in colorFields {
            well.colorWellStyle = .minimal
            if #available(macOS 14, *) { well.supportsAlpha = false }
            well.setAccessibilityLabel(label)
            well.target = self
            well.action = #selector(changeColor(_:))
            let field = NSStackView(views: [well, WorkspaceTheme.label(label, size: 12.5)])
            field.spacing = 7
            colorRow.addArrangedSubview(field)
        }

        preview.wantsLayer = true
        preview.layer?.cornerRadius = 7
        preview.layer?.masksToBounds = true
        let stack = NSStackView(views: [themes, colorRow, preview])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.detachesHiddenViews = true
        themes.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        preview.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 96).isActive = true

        let section = SettingsLayout.section("Thème du terminal", rows: [SettingsLayout.wide(stack, verticalInset: 14)])
        section.translatesAutoresizingMaskIntoConstraints = false
        addSubview(section)
        NSLayoutConstraint.activate([
            section.leadingAnchor.constraint(equalTo: leadingAnchor),
            section.trailingAnchor.constraint(equalTo: trailingAnchor),
            section.topAnchor.constraint(equalTo: topAnchor),
            section.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
    }

    public required init?(coder: NSCoder) { nil }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { deactivateColorWells() }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refresh() }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func choose(_ theme: TerminalTheme) {
        var next = style
        // Custom colors start from the theme on screen rather than from an unrelated default.
        if theme == .custom, next.customColors == nil {
            next.customColors = next.colors(for: InterfaceColorScheme(appearance: effectiveAppearance))
        }
        next.theme = theme
        settings.setTerminalStyle(next)
        refresh()
    }

    @objc private func changeColor(_ sender: NSColorWell) {
        guard style.theme == .custom, let field = colorFields.first(where: { $0.well === sender }),
              let color = sender.color.usingColorSpace(.sRGB) else { return }
        func byte(_ component: CGFloat) -> UInt32 {
            UInt32((min(1, max(0, component)) * 255).rounded())
        }
        var next = style
        var colors = next.colors
        colors[keyPath: field.key] = (byte(color.redComponent) << 16) | (byte(color.greenComponent) << 8)
            | byte(color.blueComponent)
        next.customColors = colors
        settings.setTerminalStyle(next)
        updateThemes()
        updatePreview()
    }

    public func refresh() {
        let custom = style.theme == .custom
        if !custom { deactivateColorWells() }
        colorRow.isHidden = !custom
        if custom {
            for (_, key, well) in colorFields {
                if let color = NSColor(cgColor: TerminalPalette.rgb(style.colors[keyPath: key])) { well.color = color }
            }
        }
        updateThemes()
        updatePreview()
    }

    private func updateThemes() {
        let scheme = InterfaceColorScheme(appearance: effectiveAppearance)
        let style = style
        themes.update(selected: style.theme) { theme in
            TerminalStyle(theme: theme, customColors: style.customColors).colors(for: scheme)
        }
    }

    private func deactivateColorWells() {
        for (_, _, well) in colorFields { well.deactivate() }
    }

    private func updatePreview() {
        let scheme = InterfaceColorScheme(appearance: effectiveAppearance)
        previewAppearance.setInterfaceAppearance(scheme)
        previewAppearance.apply(style)
        let color = style.colors(for: scheme).selection
        let rgb = "\((color >> 16) & 0xff);\((color >> 8) & 0xff);\(color & 0xff)"
        let esc = "\u{1b}["
        preview.terminal.feed((
            "\(esc)0m\(esc)?25l\(esc)2J\(esc)H$ git status --short\r\n"
            + "\(esc)32mA\(esc)0m  README.md\r\n"
            + "\(esc)33mM\(esc)0m  Sources/Terminal.swift\r\n"
            + "\(esc)48;2;\(rgb)m Texte sélectionné \(esc)0m"
        ).utf8)
        preview.needsDisplay = true
    }
}

import AgentsCore
import AppKit
import AppUI
import TerminalCore

public protocol TerminalStyleSettingsControlling: AnyObject {
    var terminalAppearance: TerminalAppearance { get }
    func setTerminalStyle(_ style: TerminalStyle)
}

/// The "Terminal" settings section: theme, custom colors and a live preview.
public final class TerminalStyleSettingsView: NSView {
    private let settings: TerminalStyleSettingsControlling
    private var draft: TerminalStyle
    private let previewAppearance = TerminalAppearance()
    private let preview: TerminalView
    /// Created with a title so it keeps its outlined, labeled shape; the title follows the draft.
    private let themeButton = WorkspaceButton(symbol: "chevron.up.chevron.down", help: "Terminal theme",
                                              title: TerminalTheme.termia.title)
    private let applyButton = WorkspaceButton("Apply", emphasized: true)
    private let colorRow = NSStackView()
    private let colorFields: [(label: String, key: WritableKeyPath<TerminalThemeColors, UInt32>, well: NSColorWell)] = [
        ("Background", \.background, NSColorWell()),
        ("Text", \.text, NSColorWell()),
        ("Selection", \.selection, NSColorWell()),
    ]

    public init(settings: TerminalStyleSettingsControlling) {
        self.settings = settings
        draft = settings.terminalAppearance.style
        preview = TerminalView(terminal: Terminal(), appearance: previewAppearance, interactive: false)
        super.init(frame: .zero)

        themeButton.target = self
        themeButton.action = #selector(showThemes)
        applyButton.target = self
        applyButton.action = #selector(apply)
        let themeControls = NSStackView(views: [themeButton, applyButton])
        themeControls.spacing = 8

        colorRow.spacing = 18
        for (label, _, well) in colorFields {
            well.colorWellStyle = .minimal
            if #available(macOS 14, *) { well.supportsAlpha = false }
            well.setAccessibilityLabel(label)
            well.target = self
            well.action = #selector(changeColor(_:))
            let field = NSStackView(views: [WorkspaceTheme.label(label, size: 12, color: WorkspaceTheme.muted), well])
            field.spacing = 6
            colorRow.addArrangedSubview(field)
        }

        preview.wantsLayer = true
        preview.layer?.cornerRadius = 8
        preview.layer?.masksToBounds = true
        let previewStack = NSStackView(views: [colorRow, preview])
        previewStack.orientation = .vertical
        previewStack.alignment = .leading
        previewStack.spacing = 10
        previewStack.detachesHiddenViews = true
        preview.widthAnchor.constraint(equalTo: previewStack.widthAnchor).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 96).isActive = true

        let section = SettingsLayout.section("Terminal", rows: [
            SettingsLayout.row("Theme", themeControls),
            SettingsLayout.wide(previewStack, verticalInset: 12),
        ])
        section.translatesAutoresizingMaskIntoConstraints = false
        addSubview(section)
        NSLayoutConstraint.activate([
            section.leadingAnchor.constraint(equalTo: leadingAnchor),
            section.trailingAnchor.constraint(equalTo: trailingAnchor),
            section.topAnchor.constraint(equalTo: topAnchor),
            section.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        resetDraft()
    }

    public required init?(coder: NSCoder) { nil }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { deactivateColorWells() }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { updatePreview() }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePreview()
    }

    public func resetDraft() {
        draft = settings.terminalAppearance.style
        refreshControls()
    }

    @objc private func showThemes() {
        let menu = NSMenu()
        menu.appearance = NSApp.effectiveAppearance
        for theme in TerminalTheme.allCases {
            let item = menu.addItem(withTitle: theme.title, action: #selector(chooseTheme(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = theme.rawValue
            item.state = theme == draft.theme ? .on : .off
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: themeButton.bounds.minY - 4), in: themeButton)
    }

    @objc private func chooseTheme(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let theme = TerminalTheme(rawValue: raw) else { return }
        let previousColors = draft.colors(for: InterfaceColorScheme(appearance: effectiveAppearance))
        draft.theme = theme
        if draft.theme == .custom && draft.customColors == nil { draft.customColors = previousColors }
        refreshControls()
    }

    @objc private func changeColor(_ sender: NSColorWell) {
        guard draft.theme == .custom, let field = colorFields.first(where: { $0.well === sender }),
              let color = sender.color.usingColorSpace(.sRGB) else { return }
        func byte(_ component: CGFloat) -> UInt32 {
            UInt32((min(1, max(0, component)) * 255).rounded())
        }
        var colors = draft.colors
        colors[keyPath: field.key] = (byte(color.redComponent) << 16) | (byte(color.greenComponent) << 8)
            | byte(color.blueComponent)
        draft.customColors = colors
        updatePreview()
    }

    @objc private func apply() {
        settings.setTerminalStyle(draft)
        deactivateColorWells()
        updatePreview()
    }

    private func refreshControls() {
        themeButton.title = draft.theme.title
        themeButton.setAccessibilityLabel("Terminal theme: \(draft.theme.title)")
        let custom = draft.theme == .custom
        if !custom { deactivateColorWells() }
        colorRow.isHidden = !custom
        if custom {
            for (_, key, well) in colorFields {
                if let color = NSColor(cgColor: TerminalPalette.rgb(draft.colors[keyPath: key])) { well.color = color }
            }
        }
        updatePreview()
    }

    private func deactivateColorWells() {
        for (_, _, well) in colorFields { well.deactivate() }
    }

    private func updatePreview() {
        let scheme = InterfaceColorScheme(appearance: effectiveAppearance)
        previewAppearance.setInterfaceAppearance(scheme)
        previewAppearance.apply(draft)
        applyButton.isEnabled = draft != settings.terminalAppearance.style
        let color = draft.colors(for: scheme).selection
        let rgb = "\((color >> 16) & 0xff);\((color >> 8) & 0xff);\(color & 0xff)"
        let esc = "\u{1b}["
        preview.terminal.feed((
            "\(esc)0m\(esc)?25l\(esc)2J\(esc)H$ git status --short\r\n"
            + "\(esc)32mA\(esc)0m  README.md\r\n"
            + "\(esc)33mM\(esc)0m  Sources/Terminal.swift\r\n"
            + "\(esc)48;2;\(rgb)m selected text \(esc)0m"
        ).utf8)
        preview.needsDisplay = true
    }
}

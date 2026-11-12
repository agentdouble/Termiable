import AppKit
import TerminalCore

final class TerminalStyleSettingsView: NSView {
    private let settings: TermiaSettings
    private var draft: TerminalStyle
    private let previewAppearance = TerminalAppearance()
    private let preview: TerminalView
    private let themes = NSPopUpButton()
    private let applyButton = WorkspaceButton("Apply", emphasized: true)
    private let colorRow = NSStackView()
    private let colorFields: [(label: String, key: WritableKeyPath<TerminalThemeColors, UInt32>, well: NSColorWell)] = [
        ("Background", \.background, NSColorWell()),
        ("Text", \.text, NSColorWell()),
        ("Selection", \.selection, NSColorWell()),
    ]

    init(settings: TermiaSettings) {
        self.settings = settings
        draft = settings.terminalAppearance.style
        preview = TerminalView(terminal: Terminal(), appearance: previewAppearance, interactive: false)
        super.init(frame: .zero)

        let heading = WorkspaceTheme.label("Terminal appearance", weight: .semibold)
        themes.addItems(withTitles: TerminalTheme.allCases.map(\.title))
        themes.setAccessibilityLabel("Terminal theme")
        themes.target = self
        themes.action = #selector(chooseTheme)

        applyButton.target = self
        applyButton.action = #selector(apply)
        let actions = NSStackView(views: [themes, applyButton])
        actions.spacing = 8

        colorRow.spacing = 16
        for (label, _, well) in colorFields {
            well.colorWellStyle = .minimal
            if #available(macOS 14, *) { well.supportsAlpha = false }
            well.setAccessibilityLabel(label)
            well.target = self
            well.action = #selector(changeColor(_:))
            let field = NSStackView(views: [WorkspaceTheme.label(label), well])
            field.spacing = 6
            colorRow.addArrangedSubview(field)
        }

        let stack = NSStackView(views: [heading, actions, colorRow, preview])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            preview.widthAnchor.constraint(equalTo: stack.widthAnchor),
            preview.heightAnchor.constraint(equalToConstant: 96),
        ])
        resetDraft()
    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { deactivateColorWells() }
    }

    func resetDraft() {
        draft = settings.terminalAppearance.style
        themes.selectItem(withTitle: draft.theme.title)
        refreshControls()
    }

    func refreshAppearance() { updatePreview() }

    @objc private func chooseTheme() {
        let index = themes.indexOfSelectedItem
        guard TerminalTheme.allCases.indices.contains(index) else { return }
        let previousColors = draft.colors(for: settings.interfaceAppearance)
        draft.theme = TerminalTheme.allCases[index]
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
        previewAppearance.setInterfaceAppearance(settings.interfaceAppearance)
        previewAppearance.apply(draft)
        applyButton.isEnabled = draft != settings.terminalAppearance.style
        let color = draft.colors(for: settings.interfaceAppearance).selection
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

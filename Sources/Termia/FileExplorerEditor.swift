import AppKit
import PDFKit

final class FileExplorerEditor: NSView, NSTextViewDelegate {
    let textView = ExplorerTextView()
    let scroll = NSScrollView()
    private let breadcrumb = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let status = WorkspaceTheme.label("", size: 11, color: WorkspaceTheme.muted)
    private let body = NSView()
    private var document: ExplorerDocument?
    private var coloring: DispatchWorkItem?
    private var gutter: ExplorerLineRuler?
    var onEdit: ((ExplorerDocument) -> Void)?
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?
    var onSplit: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        let split = WorkspaceButton(symbol: "rectangle.split.2x1", help: "Split Editor (⌘\\)")
        split.target = self; split.action = #selector(splitEditor)
        let header = NSStackView(views: [breadcrumb, split])
        header.spacing = 8; header.edgeInsets = NSEdgeInsets(top: 3, left: 12, bottom: 3, right: 6)
        breadcrumb.lineBreakMode = .byTruncatingHead
        breadcrumb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        breadcrumb.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [header, body, status] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor), header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor), header.heightAnchor.constraint(equalToConstant: 32),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor), body.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -4),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5), status.heightAnchor.constraint(equalToConstant: 17),
        ])
        textView.isRichText = false; textView.importsGraphics = false; textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false; textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false; textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false; textView.isGrammarCheckingEnabled = false
        textView.font = WorkspaceTheme.mono(13)
        textView.textColor = WorkspaceTheme.text; textView.insertionPointColor = WorkspaceTheme.text
        textView.backgroundColor = WorkspaceTheme.canvas
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isHorizontallyResizable = true; textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = textView.maxSize
        textView.textContainer?.widthTracksTextView = false
        textView.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        textView.usesFindBar = true; textView.isIncrementalSearchingEnabled = true
        textView.delegate = self
        textView.onSave = { [weak self] in self?.onSave?() }
        textView.onClose = { [weak self] in self?.onClose?() }
        textView.onSplit = { [weak self] in self?.onSplit?() }
        textView.setAccessibilityLabel("File contents")
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.documentView = textView
        let ruler = ExplorerLineRuler(scrollView: scroll, text: textView)
        gutter = ruler; scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true; scroll.rulersVisible = true
    }

    required init?(coder: NSCoder) { nil }
    deinit { coloring?.cancel() }

    override func layout() {
        super.layout()
        resizeText()
    }
    private func resizeText() {
        guard document?.text != nil, let manager = textView.layoutManager, let container = textView.textContainer else { return }
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let size = scroll.contentSize
        textView.setFrameSize(NSSize(width: max(size.width, used.maxX + 24), height: max(size.height, used.maxY + 16)))
    }

    func show(_ document: ExplorerDocument?) {
        if self.document === document { return }
        if let previous = self.document, previous.text != nil {
            previous.selection = textView.selectedRange(); previous.scrollY = scroll.contentView.bounds.minY
        }
        self.document = document
        coloring?.cancel()
        body.subviews.forEach { $0.removeFromSuperview() }
        textView.editorUndoManager = document?.undoManager
        breadcrumb.stringValue = document.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? ""
        breadcrumb.toolTip = document?.path
        status.stringValue = ""
        guard let document else {
            let label = WorkspaceTheme.label("Select a file", size: 14, color: WorkspaceTheme.muted)
            label.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(label)
            NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: body.centerXAnchor), label.centerYAnchor.constraint(equalTo: body.centerYAnchor)])
            return
        }
        if let text = document.text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: min(document.selection.location, (text as NSString).length), length: 0))
            mount(scroll)
            gutter?.updateLines()
            colorize()
            resizeText()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.scrollY)); scroll.reflectScrolledClipView(scroll.contentView)
            updateStatus()
        } else if document.path.lowercased().hasSuffix(".pdf"), let pdf = PDFDocument(data: document.original) {
            let view = PDFView(); view.document = pdf; view.autoScales = true
            mount(view); status.stringValue = "\(pdf.pageCount) pages"
        } else if let image = NSImage(data: document.original) {
            let view = NSImageView(); view.image = image; view.imageScaling = .scaleProportionallyDown
            mount(view)
            status.stringValue = "\(Int(image.size.width)) × \(Int(image.size.height)) · \(ByteCountFormatter.string(fromByteCount: Int64(document.original.count), countStyle: .file))"
        } else {
            let label = WorkspaceTheme.label("Binary file · \(ByteCountFormatter.string(fromByteCount: Int64(document.original.count), countStyle: .file))", color: WorkspaceTheme.muted)
            label.alignment = .center; mount(label)
        }
    }

    func synchronize(_ document: ExplorerDocument) {
        guard self.document === document, textView.string != document.text, let text = document.text else { return }
        let range = textView.selectedRange()
        textView.string = text
        textView.setSelectedRange(NSRange(location: min(range.location, (text as NSString).length), length: 0))
        gutter?.updateLines(); colorize(); updateStatus()
    }

    private func mount(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: body.leadingAnchor), view.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            view.topAnchor.constraint(equalTo: body.topAnchor), view.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
    }

    func focus() { if document?.text != nil { window?.makeFirstResponder(textView) } }
    @objc private func splitEditor() { onSplit?() }
    func textDidChange(_ notification: Notification) {
        guard let document else { return }
        document.text = textView.string; document.preview = false
        gutter?.updateLines(); updateStatus()
        onEdit?(document)
        resizeText()
        coloring?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.colorize() }
        coloring = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    func textViewDidChangeSelection(_ notification: Notification) { updateStatus() }

    private func updateStatus() {
        guard let document, document.text != nil else { return }
        let value = textView.string as NSString
        let location = min(textView.selectedRange().location, value.length)
        let prefix = value.substring(to: location)
        let line = prefix.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        let column = location - (value.lineRange(for: NSRange(location: location, length: 0)).location) + 1
        let ending = textView.string.contains("\r\n") ? "CRLF" : "LF"
        status.stringValue = "Ln \(line), Col \(column)    \(document.encoding == .utf8 ? "UTF-8" : "UTF-16")    \(ending)"
    }

    private func colorize() {
        guard let document, document.text != nil, let storage = textView.textStorage else { return }
        let text = textView.string
        let range = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.addAttributes([.foregroundColor: WorkspaceTheme.text, .font: WorkspaceTheme.mono(13)], range: range)
        let ext = URL(fileURLWithPath: document.path).pathExtension.lowercased()
        if storage.length < 300_000, ["swift", "js", "ts", "jsx", "tsx", "json", "py", "rb", "go", "rs", "c", "cpp", "h", "css", "sh", "yaml", "yml", "toml"].contains(ext) {
            let patterns: [(String, NSColor)] = [
                (#"\b(?:import|from|let|var|const|func|function|class|struct|enum|return|if|else|guard|for|while|switch|case|break|continue|throw|throws|try|catch|async|await|public|private|static|final|def|in|True|False|None|true|false|null|nil)\b"#, .systemPurple),
                (#"\b[0-9]+(?:\.[0-9]+)?\b"#, .systemOrange),
                (#"\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*'"#, .systemGreen),
                (#"(?m)//[^\n]*|/\*[\s\S]*?\*/"#, .systemGray),
            ]
            for (pattern, color) in patterns {
                if let expression = try? NSRegularExpression(pattern: pattern) {
                    for match in expression.matches(in: text, range: range) { storage.addAttribute(.foregroundColor, value: color, range: match.range) }
                }
            }
        }
        storage.endEditing()
    }
}

final class ExplorerTextView: NSTextView {
    var editorUndoManager: UndoManager?
    override var undoManager: UndoManager? { editorUndoManager }
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?
    var onSplit: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "s": onSave?(); return true
            case "w": onClose?(); return true
            case "f":
                let item = NSMenuItem(); item.tag = NSTextFinder.Action.showFindInterface.rawValue
                performFindPanelAction(item); return true
            case "z": undoManager?.undo(); return true
            case "\\": onSplit?(); return true
            default: break
            }
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            undoManager?.redo(); return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func insertTab(_ sender: Any?) { insertText("    ", replacementRange: selectedRange()) }
    override func insertNewline(_ sender: Any?) {
        let source = string as NSString
        let line = source.substring(with: source.lineRange(for: NSRange(location: selectedRange().location, length: 0)))
        let indentation = String(line.prefix { $0 == " " || $0 == "\t" })
        insertText((string.contains("\r\n") ? "\r\n" : "\n") + indentation, replacementRange: selectedRange())
    }
}

private final class ExplorerLineRuler: NSRulerView {
    private weak var text: NSTextView?
    private var starts = [0]
    init(scrollView: NSScrollView, text: NSTextView) {
        self.text = text
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = text; ruleThickness = 52
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func updateLines() {
        starts = [0]
        if let text {
            for (index, code) in text.string.utf16.enumerated() where code == 10 { starts.append(index + 1) }
        }
        needsDisplay = true
    }
    override func drawHashMarksAndLabels(in rect: NSRect) {
        WorkspaceTheme.canvas.setFill(); rect.fill()
        guard let text, let manager = text.layoutManager, let container = text.textContainer, let scrollView else { return }
        let visible = scrollView.contentView.bounds
        let glyphs = manager.glyphRange(forBoundingRect: visible, in: container)
        let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        for (index, start) in starts.enumerated() where start >= max(0, characters.location - 1) && start <= NSMaxRange(characters) {
            let y: CGFloat
            if start < (text.string as NSString).length {
                let glyph = manager.glyphIndexForCharacter(at: start)
                y = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            } else { y = manager.extraLineFragmentRect.minY }
            let label = "\(index + 1)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: WorkspaceTheme.mono(12), .foregroundColor: WorkspaceTheme.muted]
            label.draw(at: NSPoint(x: ruleThickness - label.size(withAttributes: attributes).width - 12,
                                  y: y + text.textContainerInset.height - visible.minY), withAttributes: attributes)
        }
    }
}

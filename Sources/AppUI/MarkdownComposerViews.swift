import AppKit

/// Flipped document view so chat messages flow top-to-bottom naturally inside an `NSScrollView`.
public final class ChatFlippedDocumentView: NSView {
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    public required init?(coder: NSCoder) { nil }

    public override var isFlipped: Bool { true }
}

/// Auto-sizing Markdown text view backed by `KanbanMarkdownTextView` + `KanbanMarkdownRenderer`.
public final class ChatMarkdownView: NSView, NSTextViewDelegate {
    public var onOpenURL: ((URL) -> Void)?

    private let textView = KanbanMarkdownTextView()
    private var heightConstraint: NSLayoutConstraint?
    private var rawMarkdown = ""
    private var lastMeasuredWidth: CGFloat = 0
    private var textColor: NSColor
    private var fontSize: CGFloat

    /// `conversational` drops the outlines and strong underlines suited to a document.
    public init(fontSize: CGFloat = 13.5, textColor: NSColor? = nil, conversational: Bool = false) {
        self.fontSize = fontSize
        self.textColor = textColor ?? WorkspaceTheme.text
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.linkTextAttributes = [
            .foregroundColor: WorkspaceTheme.accent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: conversational ? WorkspaceTheme.accent.withAlphaComponent(0.35) : WorkspaceTheme.accent,
            .cursor: NSCursor.pointingHand,
        ]
        textView.softCodeBlocks = conversational
        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textView)

        let height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .init(999)
        heightConstraint = height

        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
    }

    public required init?(coder: NSCoder) { nil }

    public func setMarkdown(_ markdown: String) {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != rawMarkdown || (trimmed.isEmpty && (textView.textStorage?.length ?? 0) > 0) else {
            return
        }
        rawMarkdown = trimmed
        let style = KanbanMarkdownRenderer.Style(
            baseFontSize: fontSize,
            treatFirstLineAsTitle: false,
            textColor: textColor,
            allowFileLinks: true
        )
        let rendered = KanbanMarkdownRenderer.render(trimmed, style: style)
        textView.textStorage?.setAttributedString(rendered)
        textView.needsDisplay = true
        recalculateHeight(force: true)
    }

    public override func layout() {
        super.layout()
        recalculateHeight(force: false)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        recalculateHeight(force: true)
        textView.needsDisplay = true
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let current = rawMarkdown
        rawMarkdown = ""
        setMarkdown(current)
    }

    private func recalculateHeight(force: Bool) {
        let width = bounds.width > 20 ? bounds.width : 540
        if let container = textView.textContainer, abs(container.containerSize.width - width) > 0.5 {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        guard force || abs(width - lastMeasuredWidth) > 1 else { return }
        lastMeasuredWidth = width
        guard let storage = textView.textStorage, storage.length > 0 else {
            heightConstraint?.constant = 0
            return
        }
        let target: CGFloat
        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            target = max(18, ceil(used.height) + 2)
        } else {
            let measured = KanbanMarkdownRenderer.measuredHeight(
                for: storage,
                width: width,
                inset: .zero
            )
            target = max(18, ceil(measured) + 2)
        }
        if abs((heightConstraint?.constant ?? 0) - target) > 0.5 {
            heightConstraint?.constant = target
        }
        textView.needsDisplay = true
    }

    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url: URL?
        if let direct = link as? URL {
            url = direct
        } else if let str = link as? String {
            url = URL(string: str)
        } else {
            url = nil
        }
        guard let url else { return false }
        if Self.isValidWebURL(url) {
            if let onOpenURL {
                onOpenURL(url)
            } else {
                NSWorkspace.shared.open(url)
            }
            return true
        }
        if url.isFileURL {
            let cleanFileURL = URL(fileURLWithPath: url.path)
            if let onOpenURL {
                onOpenURL(cleanFileURL)
            } else {
                NSWorkspace.shared.open(cleanFileURL)
            }
            return true
        }
        return false
    }

    private static func isValidWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }
}

/// Multiline composer input view: Return submits, Shift+Return inserts a newline, placeholder draws cleanly.
public final class ChatInputTextView: NSTextView {
    public static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "tif", "bmp",
    ]

    public var placeholderText = "Décrire une tâche…" {
        didSet { needsDisplay = true }
    }
    public var onSubmit: (() -> Void)?
    public var onFocusChanged: ((Bool) -> Void)?
    public var onTextChanged: (() -> Void)?
    public var onSelectionChanged: (() -> Void)?
    /// Optional key interceptor (used by inline autocomplete menus for ↑/↓/Tab/Return/Esc).
    public var onSpecialKey: ((NSEvent) -> Bool)?
    /// Optional image paste interceptor (used by Chatable to attach clipboard images on ⌘V).
    public var onPasteImages: (([NSImage], [URL]) -> Bool)?

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChanged?(true) }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChanged?(false) }
        return ok
    }

    public override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChanged?()
    }

    public override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !stillSelectingFlag {
            onSelectionChanged?()
        }
    }

    public override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if let onPasteImages,
           (item.action == #selector(NSText.paste(_:)) || item.action == #selector(NSTextView.pasteAsPlainText(_:))),
           Self.pasteboardContainsImage(NSPasteboard.general) {
            _ = onPasteImages
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPasteImages != nil,
           event.type == .keyDown,
           let chars = event.charactersIgnoringModifiers?.lowercased(),
           chars == "v" {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (flags == .command || flags == .control),
               window?.firstResponder === self,
               handleImagePaste(from: NSPasteboard.general) {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func paste(_ sender: Any?) {
        if handleImagePaste(from: NSPasteboard.general) {
            return
        }
        super.paste(sender)
    }

    public override func pasteAsPlainText(_ sender: Any?) {
        let pb = NSPasteboard.general
        if pb.string(forType: .string) == nil, handleImagePaste(from: pb) {
            return
        }
        super.pasteAsPlainText(sender)
    }

    public static func pasteboardContainsImage(_ pb: NSPasteboard) -> Bool {
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL],
           fileURLs.contains(where: { supportedImageExtensions.contains($0.pathExtension.lowercased()) }) {
            return true
        }
        if pb.data(forType: .png) != nil || pb.data(forType: .tiff) != nil {
            return true
        }
        if NSImage.canInit(with: pb) {
            return true
        }
        return false
    }

    @discardableResult
    public func handleImagePaste(from pb: NSPasteboard) -> Bool {
        guard let onPasteImages else { return false }
        var urls: [URL] = []
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL] {
            urls = fileURLs.filter { Self.supportedImageExtensions.contains($0.pathExtension.lowercased()) }
        }
        var images: [NSImage] = []
        if urls.isEmpty {
            if let pngData = pb.data(forType: .png), let img = NSImage(data: pngData) {
                images = [img]
            } else if let tiffData = pb.data(forType: .tiff), let img = NSImage(data: tiffData) {
                images = [img]
            } else if let img = NSImage(pasteboard: pb) {
                images = [img]
            }
        }
        guard !urls.isEmpty || !images.isEmpty else { return false }
        return onPasteImages(images, urls)
    }

    public override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if onSpecialKey?(event) == true {
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if onPasteImages != nil,
           flags == .control,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           handleImagePaste(from: NSPasteboard.general) {
            return
        }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderText.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? WorkspaceTheme.ui(13.5),
            .foregroundColor: WorkspaceTheme.muted,
        ]
        let origin = NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
            y: textContainerInset.height
        )
        (placeholderText as NSString).draw(at: origin, withAttributes: attrs)
    }
}

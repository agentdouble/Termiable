import AppUI
import RemoteSSH
import AppKit

public enum GitDiffColors {
    public static let additionBackground = dynamic(night: 0x2ea043, nightAlpha: 0.19, day: 0x2da44e, dayAlpha: 0.14)
    public static let additionHighlight = dynamic(night: 0x2ea043, nightAlpha: 0.44, day: 0x2da44e, dayAlpha: 0.34)
    public static let additionText = dynamic(night: 0x7ee787, nightAlpha: 1, day: 0x1a7f37, dayAlpha: 1)

    public static let deletionBackground = dynamic(night: 0xf85149, nightAlpha: 0.19, day: 0xcf222e, dayAlpha: 0.13)
    public static let deletionHighlight = dynamic(night: 0xf85149, nightAlpha: 0.44, day: 0xcf222e, dayAlpha: 0.30)
    public static let deletionText = dynamic(night: 0xff948a, nightAlpha: 1, day: 0xcf222e, dayAlpha: 1)

    public static let hunkBackground = dynamic(night: 0x388bfd, nightAlpha: 0.14, day: 0x1f5160, dayAlpha: 0.09)
    public static let hunkText = dynamic(night: 0x8ec5ff, nightAlpha: 1, day: 0x1f5160, dayAlpha: 1)

    public static let fileHeaderBackground = WorkspaceTheme.sidebar
    public static let fillerBackground = dynamic(night: 0xf1eed2, nightAlpha: 0.04, day: 0x0e1a33, dayAlpha: 0.045)
    public static let noticeBackground = dynamic(night: 0xf1eed2, nightAlpha: 0.05, day: 0x0e1a33, dayAlpha: 0.05)

    public static let modifiedBadge = dynamic(night: 0xf2cc60, nightAlpha: 1, day: 0x9a6700, dayAlpha: 1)
    public static let renamedBadge = dynamic(night: 0x79c0ff, nightAlpha: 1, day: 0x0969da, dayAlpha: 1)
    public static let liveDot = dynamic(night: 0x3fb950, nightAlpha: 1, day: 0x1a7f37, dayAlpha: 1)

    public static func statusColor(for status: GitFileStatus) -> NSColor {
        switch status {
        case .added, .untracked: return additionText
        case .deleted: return deletionText
        case .modified: return modifiedBadge
        case .renamed, .copied: return renamedBadge
        case .unmerged: return WorkspaceTheme.attention
        }
    }

    private static func dynamic(night: UInt32, nightAlpha: CGFloat, day: UInt32, dayAlpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? night : day
            let alpha = isDark ? nightAlpha : dayAlpha
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: alpha
            )
        }
    }
}

public struct GitDiffRenderRow {
    public enum Kind {
        case fileHeader
        case hunkHeader
        case context
        case addition
        case deletion
        case notice
        case filler
    }

    public let kind: Kind
    public let oldNumber: Int?
    public let newNumber: Int?
    public let marker: String
    public let utf16Start: Int
    public let isHunkStart: Bool
}

/// Read-only monospaced text view that paints full-width diff row backgrounds beneath intraline
/// highlights and native selection.
public final class GitDiffTextView: NSTextView {
    public var rows: [GitDiffRenderRow] = []

    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    public convenience init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: CGFloat(1e7), height: CGFloat(1e7)))
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        drawsBackground = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        textContainerInset = NSSize(width: 8, height: 6)
        isHorizontallyResizable = true
        isVerticallyResizable = true
        autoresizingMask = []
        clipsToBounds = true
        minSize = .zero
        maxSize = NSSize(width: CGFloat(1e7), height: CGFloat(1e7))
        textContainer?.containerSize = maxSize
        textContainer?.widthTracksTextView = false
        textContainer?.lineFragmentPadding = 4
        setAccessibilityLabel("Contenu du Git Diff")
    }

    public override func drawBackground(in rect: NSRect) {
        WorkspaceTheme.canvas.setFill()
        rect.fill()

        guard !rows.isEmpty, let manager = layoutManager, let container = textContainer else {
            super.drawBackground(in: rect)
            return
        }

        let inset = textContainerInset
        let fillWidth = max(bounds.width, enclosingScrollView?.contentSize.width ?? bounds.width)
        let queryRect = NSRect(x: 0, y: max(0, rect.minY - inset.height), width: max(fillWidth, rect.maxX), height: rect.height + inset.height * 2)
        let glyphRange = manager.glyphRange(forBoundingRect: queryRect, in: container)
        let charRange = manager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        if charRange.location != NSNotFound {
            let first = rowIndex(at: charRange.location)
            let last = min(rows.count - 1, rowIndex(at: NSMaxRange(charRange)) + 1)
            let textLength = textStorage?.length ?? 0

            for index in first...last {
                let row = rows[index]
                let bg = backgroundColor(for: row.kind)
                if bg == nil && row.kind != .fileHeader { continue }
                let lineRect = visualLineRect(forRowAt: index, manager: manager, textLength: textLength)
                let band = NSRect(x: 0, y: lineRect.minY + inset.height, width: fillWidth, height: lineRect.height)
                if !band.intersects(rect) { continue }
                if let bg {
                    bg.setFill()
                    band.fill()
                }
                if row.kind == .fileHeader {
                    WorkspaceTheme.border.setFill()
                    NSRect(x: 0, y: band.minY, width: fillWidth, height: 1).fill()
                    NSRect(x: 0, y: band.maxY - 1, width: fillWidth, height: 1).fill()
                }
            }
        }

        // Paints selection highlights and intraline .backgroundColor attributes above our row tints.
        super.drawBackground(in: rect)
    }

    public func rowIndex(at utf16Location: Int) -> Int {
        guard !rows.isEmpty else { return 0 }
        var low = 0
        var high = rows.count
        while low < high {
            let mid = low + (high - low) / 2
            if rows[mid].utf16Start <= utf16Location { low = mid + 1 }
            else { high = mid }
        }
        return max(0, min(rows.count - 1, low - 1))
    }

    public func visualLineRect(forRowAt index: Int, manager: NSLayoutManager, textLength: Int) -> NSRect {
        let start = rows[index].utf16Start
        if start < textLength {
            let glyph = manager.glyphIndexForCharacter(at: start)
            return manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        return manager.extraLineFragmentRect
    }

    public func yOffset(forRowAt index: Int) -> CGFloat? {
        guard rows.indices.contains(index), let manager = layoutManager, let container = textContainer else { return nil }
        manager.ensureLayout(for: container)
        let rect = visualLineRect(forRowAt: index, manager: manager, textLength: textStorage?.length ?? 0)
        return rect.minY + textContainerInset.height
    }

    public func backgroundColor(for kind: GitDiffRenderRow.Kind) -> NSColor? {
        switch kind {
        case .addition: return GitDiffColors.additionBackground
        case .deletion: return GitDiffColors.deletionBackground
        case .hunkHeader: return GitDiffColors.hunkBackground
        case .fileHeader: return GitDiffColors.fileHeaderBackground
        case .filler: return GitDiffColors.fillerBackground
        case .notice: return GitDiffColors.noticeBackground
        case .context: return nil
        }
    }
}

public final class GitDiffGutterRuler: NSRulerView {
    public enum Mode {
        case unified
        case splitLeft
        case splitRight

        public var thickness: CGFloat {
            switch self {
            case .unified: return 92
            case .splitLeft, .splitRight: return 56
            }
        }
    }

    private weak var textView: GitDiffTextView?
    public let mode: Mode

    public init(scrollView: NSScrollView, textView: GitDiffTextView, mode: Mode) {
        self.textView = textView
        self.mode = mode
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = mode.thickness
    }

    public required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func drawHashMarksAndLabels(in rect: NSRect) {
        WorkspaceTheme.canvas.setFill()
        rect.fill()

        guard let textView, let manager = textView.layoutManager, let container = textView.textContainer,
              let scrollView, !textView.rows.isEmpty else {
            drawDivider(in: rect)
            return
        }

        let visible = scrollView.contentView.bounds
        let inset = textView.textContainerInset
        let query = NSRect(x: 0, y: max(0, visible.minY - inset.height), width: max(textView.bounds.width, visible.width), height: visible.height + inset.height * 2)
        let glyphs = manager.glyphRange(forBoundingRect: query, in: container)
        let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard chars.location != NSNotFound else {
            drawDivider(in: rect)
            return
        }

        let first = textView.rowIndex(at: chars.location)
        let last = min(textView.rows.count - 1, textView.rowIndex(at: NSMaxRange(chars)) + 1)
        let textLength = textView.textStorage?.length ?? 0
        let numberAttrs: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.mono(11),
            .foregroundColor: WorkspaceTheme.muted,
        ]
        let addMarkerAttrs: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.mono(11.5, weight: .semibold),
            .foregroundColor: GitDiffColors.additionText,
        ]
        let delMarkerAttrs: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.mono(11.5, weight: .semibold),
            .foregroundColor: GitDiffColors.deletionText,
        ]

        for index in first...last {
            let row = textView.rows[index]
            let lineRect = textView.visualLineRect(forRowAt: index, manager: manager, textLength: textLength)
            let y = lineRect.minY + inset.height - visible.minY
            let band = NSRect(x: 0, y: y, width: ruleThickness, height: lineRect.height)
            if !band.intersects(rect) { continue }

            if let bg = textView.backgroundColor(for: row.kind) {
                bg.setFill()
                band.fill()
            }
            if row.kind == .fileHeader {
                WorkspaceTheme.border.setFill()
                NSRect(x: 0, y: band.minY, width: ruleThickness, height: 1).fill()
                NSRect(x: 0, y: band.maxY - 1, width: ruleThickness, height: 1).fill()
            }

            let textY = y + max(0, (lineRect.height - 14) / 2)
            switch mode {
            case .unified:
                if let old = row.oldNumber {
                    let s = "\(old)" as NSString
                    let w = s.size(withAttributes: numberAttrs).width
                    s.draw(at: NSPoint(x: 36 - w, y: textY), withAttributes: numberAttrs)
                }
                if let new = row.newNumber {
                    let s = "\(new)" as NSString
                    let w = s.size(withAttributes: numberAttrs).width
                    s.draw(at: NSPoint(x: 74 - w, y: textY), withAttributes: numberAttrs)
                }
                if !row.marker.isEmpty {
                    let attrs = row.kind == .addition ? addMarkerAttrs : delMarkerAttrs
                    (row.marker as NSString).draw(at: NSPoint(x: 80, y: textY), withAttributes: attrs)
                }
            case .splitLeft:
                if let old = row.oldNumber {
                    let s = "\(old)" as NSString
                    let w = s.size(withAttributes: numberAttrs).width
                    s.draw(at: NSPoint(x: 38 - w, y: textY), withAttributes: numberAttrs)
                }
                if !row.marker.isEmpty {
                    (row.marker as NSString).draw(at: NSPoint(x: 44, y: textY), withAttributes: delMarkerAttrs)
                }
            case .splitRight:
                if let new = row.newNumber {
                    let s = "\(new)" as NSString
                    let w = s.size(withAttributes: numberAttrs).width
                    s.draw(at: NSPoint(x: 38 - w, y: textY), withAttributes: numberAttrs)
                }
                if !row.marker.isEmpty {
                    (row.marker as NSString).draw(at: NSPoint(x: 44, y: textY), withAttributes: addMarkerAttrs)
                }
            }
        }
        drawDivider(in: rect)
    }

    private func drawDivider(in rect: NSRect) {
        WorkspaceTheme.border.setFill()
        NSRect(x: ruleThickness - 1, y: rect.minY, width: 1, height: rect.height).fill()
    }
}

/// Renders structured Git diffs in either Unified or synchronized Side-by-Side Split mode.
public final class GitDiffCodeView: NSView, NSSplitViewDelegate {
    private let unifiedScroll = NSScrollView()
    public let unifiedText = GitDiffTextView()
    private var unifiedRuler: GitDiffGutterRuler?

    private let splitView = NSSplitView()
    private let leftScroll = NSScrollView()
    private let rightScroll = NSScrollView()
    public let leftText = GitDiffTextView()
    public let rightText = GitDiffTextView()
    private var leftRuler: GitDiffGutterRuler?
    private var rightRuler: GitDiffGutterRuler?

    private let emptyContainer = NSStackView()
    private let emptyIcon = NSImageView()
    private let emptyTitle = WorkspaceTheme.label("", size: 15, weight: .medium)
    private let emptySubtitle = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)

    private var currentFiles: [GitDiffFile] = []
    private var currentMode: GitDiffViewMode = .unified
    private var currentIncludeHeaders = false
    private var syncingScroll = false
    private var scrollObservers: [NSObjectProtocol] = []
    private var didInitialSplitLayout = false

    public override init(frame: NSRect) {
        super.init(frame: frame.isEmpty ? NSRect(x: 0, y: 0, width: 600, height: 400) : frame)
        clipsToBounds = true
        WorkspaceTheme.fill(self, color: WorkspaceTheme.canvas)
        configureScroll(unifiedScroll, text: unifiedText, mode: .unified, rulerSlot: &unifiedRuler)
        configureScroll(leftScroll, text: leftText, mode: .splitLeft, rulerSlot: &leftRuler)
        configureScroll(rightScroll, text: rightText, mode: .splitRight, rulerSlot: &rightRuler)

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        splitView.clipsToBounds = true
        splitView.addArrangedSubview(leftScroll)
        splitView.addArrangedSubview(rightScroll)

        emptyContainer.orientation = .vertical
        emptyContainer.alignment = .centerX
        emptyContainer.spacing = 8
        emptyIcon.imageScaling = .scaleProportionallyDown
        emptyTitle.alignment = .center
        emptySubtitle.alignment = .center
        emptySubtitle.maximumNumberOfLines = 3
        emptySubtitle.lineBreakMode = .byTruncatingMiddle
        emptyContainer.addArrangedSubview(emptyIcon)
        emptyContainer.addArrangedSubview(emptyTitle)
        emptyContainer.addArrangedSubview(emptySubtitle)

        for view in [unifiedScroll, splitView, emptyContainer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let emptyMaxWidth = emptyContainer.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32)
        emptyMaxWidth.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            unifiedScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            unifiedScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            unifiedScroll.topAnchor.constraint(equalTo: topAnchor),
            unifiedScroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            splitView.leadingAnchor.constraint(equalTo: leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: trailingAnchor),
            splitView.topAnchor.constraint(equalTo: topAnchor),
            splitView.bottomAnchor.constraint(equalTo: bottomAnchor),

            emptyContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyMaxWidth,
            emptyIcon.widthAnchor.constraint(equalToConstant: 28),
            emptyIcon.heightAnchor.constraint(equalToConstant: 28),
        ])

        leftScroll.contentView.postsBoundsChangedNotifications = true
        rightScroll.contentView.postsBoundsChangedNotifications = true
        scrollObservers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: leftScroll.contentView, queue: .main
        ) { [weak self] _ in self?.synchronizeScroll(from: self?.leftScroll, to: self?.rightScroll) })
        scrollObservers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: rightScroll.contentView, queue: .main
        ) { [weak self] _ in self?.synchronizeScroll(from: self?.rightScroll, to: self?.leftScroll) })

        unifiedScroll.isHidden = true
        splitView.isHidden = true
        emptyContainer.isHidden = true
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        for observer in scrollObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private func configureScroll(_ scroll: NSScrollView, text: GitDiffTextView, mode: GitDiffGutterRuler.Mode,
                                 rulerSlot: inout GitDiffGutterRuler?) {
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.documentView = text
        let ruler = GitDiffGutterRuler(scrollView: scroll, textView: text, mode: mode)
        ruler.clipsToBounds = true
        rulerSlot = ruler
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
    }

    public override func layout() {
        super.layout()
        if !splitView.isHidden && splitView.bounds.width > 0 && !didInitialSplitLayout {
            didInitialSplitLayout = true
            splitView.setPosition(splitView.bounds.width / 2, ofDividerAt: 0)
        }
        resizeText(unifiedText, in: unifiedScroll)
        resizeText(leftText, in: leftScroll)
        resizeText(rightText, in: rightScroll)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if !currentFiles.isEmpty && emptyContainer.isHidden {
            render(files: currentFiles, mode: currentMode, includeFileHeaders: currentIncludeHeaders, preserveScroll: true)
        }
    }

    public func showEmpty(symbol: String, title: String, subtitle: String) {
        currentFiles = []
        unifiedScroll.isHidden = true
        splitView.isHidden = true
        emptyContainer.isHidden = false
        emptyIcon.image = WorkspaceTheme.symbol(symbol, size: 24, weight: .regular, color: WorkspaceTheme.muted)
        emptyTitle.stringValue = title
        emptySubtitle.stringValue = subtitle
        emptySubtitle.isHidden = subtitle.isEmpty
    }

    public func render(files: [GitDiffFile], mode: GitDiffViewMode, includeFileHeaders: Bool, preserveScroll: Bool) {
        let sameMode = currentMode == mode
        let savedRelativeOrigin: NSPoint? = (preserveScroll && sameMode) ? relativeScrollOrigin(of: activeScrollView) : nil
        currentFiles = files
        currentMode = mode
        currentIncludeHeaders = includeFileHeaders
        emptyContainer.isHidden = true

        switch mode {
        case .unified:
            splitView.isHidden = true
            unifiedScroll.isHidden = false
            let built = buildUnifiedContent(files: files, includeFileHeaders: includeFileHeaders)
            apply(built, to: unifiedText, in: unifiedScroll, ruler: unifiedRuler, restoreRelative: savedRelativeOrigin)
        case .split:
            unifiedScroll.isHidden = true
            splitView.isHidden = false
            let (leftBuilt, rightBuilt) = buildSplitContent(files: files, includeFileHeaders: includeFileHeaders)
            apply(leftBuilt, to: leftText, in: leftScroll, ruler: leftRuler, restoreRelative: savedRelativeOrigin)
            apply(rightBuilt, to: rightText, in: rightScroll, ruler: rightRuler, restoreRelative: savedRelativeOrigin)
            if splitView.bounds.width > 0 && !didInitialSplitLayout {
                didInitialSplitLayout = true
                splitView.setPosition(splitView.bounds.width / 2, ofDividerAt: 0)
            }
        }
    }

    public var activeTextView: GitDiffTextView {
        currentMode == .split ? rightText : unifiedText
    }

    private var activeScrollView: NSScrollView {
        currentMode == .split ? rightScroll : unifiedScroll
    }

    public func jumpToHunk(delta: Int) {
        let textView = activeTextView
        let scroll = activeScrollView
        let hunkRows = textView.rows.enumerated().compactMap { $0.element.isHunkStart ? $0.offset : nil }
        guard !hunkRows.isEmpty else { return }

        let currentY = scroll.contentView.bounds.minY
        let offsets = hunkRows.compactMap { row -> (Int, CGFloat)? in
            textView.yOffset(forRowAt: row).map { (row, $0) }
        }
        guard !offsets.isEmpty else { return }

        let targetY: CGFloat
        if delta > 0 {
            targetY = offsets.first(where: { $0.1 > currentY + 4 })?.1 ?? offsets.first!.1
        } else {
            targetY = offsets.last(where: { $0.1 < currentY - 4 })?.1 ?? offsets.last!.1
        }
        let rel = relativeScrollOrigin(of: scroll)
        self.scroll(scroll, toRelative: NSPoint(x: rel.x, y: targetY))
        if currentMode == .split {
            synchronizeScroll(from: rightScroll, to: leftScroll)
        }
    }

    public func focusFindBar() {
        let text = activeTextView
        window?.makeFirstResponder(text)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        text.performFindPanelAction(item)
    }

    public func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let divider = splitView.dividerThickness
        let available = max(0, splitView.bounds.width - divider)
        let leftWidth = (available / 2).rounded()
        leftScroll.frame = NSRect(x: 0, y: 0, width: leftWidth, height: splitView.bounds.height)
        rightScroll.frame = NSRect(x: leftWidth + divider, y: 0, width: max(0, available - leftWidth), height: splitView.bounds.height)
    }

    private func minOrigin(of scroll: NSScrollView) -> NSPoint {
        let rulerWidth = (scroll.hasVerticalRuler && scroll.rulersVisible) ? (scroll.verticalRulerView?.ruleThickness ?? 0) : 0
        return NSPoint(x: -rulerWidth, y: 0)
    }

    private func relativeScrollOrigin(of scroll: NSScrollView) -> NSPoint {
        let origin = scroll.contentView.bounds.origin
        let base = minOrigin(of: scroll)
        return NSPoint(x: max(0, origin.x - base.x), y: max(0, origin.y - base.y))
    }

    private func scroll(_ scroll: NSScrollView, toRelative relative: NSPoint) {
        let base = minOrigin(of: scroll)
        let desired = NSPoint(x: base.x + max(0, relative.x), y: base.y + max(0, relative.y))
        let constrained = scroll.contentView.constrainBoundsRect(NSRect(origin: desired, size: scroll.contentView.bounds.size)).origin
        if scroll.contentView.bounds.origin != constrained {
            scroll.contentView.scroll(to: constrained)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func synchronizeScroll(from source: NSScrollView?, to destination: NSScrollView?) {
        guard !syncingScroll, let source, let destination else { return }
        syncingScroll = true
        defer { syncingScroll = false }
        scroll(destination, toRelative: relativeScrollOrigin(of: source))
    }

    private struct BuiltDocument {
        let attributed: NSAttributedString
        let rows: [GitDiffRenderRow]
    }

    private func apply(_ built: BuiltDocument, to textView: GitDiffTextView, in scroll: NSScrollView,
                       ruler: GitDiffGutterRuler?, restoreRelative: NSPoint?) {
        textView.rows = built.rows
        textView.textStorage?.setAttributedString(built.attributed)
        resizeText(textView, in: scroll)
        self.scroll(scroll, toRelative: restoreRelative ?? .zero)
        textView.needsDisplay = true
        ruler?.needsDisplay = true
    }

    private func resizeText(_ textView: GitDiffTextView, in scroll: NSScrollView) {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return }
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let rulerWidth = (scroll.hasVerticalRuler && scroll.rulersVisible) ? (scroll.verticalRulerView?.ruleThickness ?? 0) : 0
        let visibleWidth = max(0, scroll.contentSize.width - rulerWidth)
        let size = NSSize(width: max(visibleWidth, used.maxX + 28), height: max(scroll.contentSize.height, used.maxY + 16))
        let targetFrame = NSRect(origin: .zero, size: size)
        if textView.frame != targetFrame {
            textView.frame = targetFrame
        }
    }

    private func baseAttributes(color: NSColor, weight: NSFont.Weight = .regular) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 19
        paragraph.maximumLineHeight = 19
        return [
            .font: WorkspaceTheme.mono(12.5, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    }

    private func fileHeaderAttributed(_ file: GitDiffFile) -> NSAttributedString {
        let base = baseAttributes(color: WorkspaceTheme.text, weight: .semibold)
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: "[\(file.status.badge)] ", attributes: baseAttributes(color: GitDiffColors.statusColor(for: file.status), weight: .bold)))
        result.append(NSAttributedString(string: file.displayPath, attributes: base))
        if file.additions > 0 {
            result.append(NSAttributedString(string: "   +\(file.additions)", attributes: baseAttributes(color: GitDiffColors.additionText, weight: .semibold)))
        }
        if file.deletions > 0 {
            result.append(NSAttributedString(string: file.additions > 0 ? "  −\(file.deletions)" : "   −\(file.deletions)",
                                             attributes: baseAttributes(color: GitDiffColors.deletionText, weight: .semibold)))
        }
        return result
    }

    private func buildUnifiedContent(files: [GitDiffFile], includeFileHeaders: Bool) -> BuiltDocument {
        let result = NSMutableAttributedString()
        var rows: [GitDiffRenderRow] = []

        let codeAttrs = baseAttributes(color: WorkspaceTheme.text)
        let hunkAttrs = baseAttributes(color: GitDiffColors.hunkText)
        let noticeAttrs = baseAttributes(color: WorkspaceTheme.muted)

        func appendAttributedRow(_ content: NSAttributedString, kind: GitDiffRenderRow.Kind,
                                 old: Int? = nil, new: Int? = nil, marker: String = "",
                                 isHunkStart: Bool = false) {
            let start = result.length
            rows.append(GitDiffRenderRow(kind: kind, oldNumber: old, newNumber: new, marker: marker,
                                         utf16Start: start, isHunkStart: isHunkStart))
            result.append(content)
            result.append(NSAttributedString(string: "\n", attributes: codeAttrs))
        }

        func appendRow(_ text: String, attrs: [NSAttributedString.Key: Any], kind: GitDiffRenderRow.Kind,
                       old: Int? = nil, new: Int? = nil, marker: String = "",
                       isHunkStart: Bool = false, intraline: [(NSRange, NSColor)] = []) {
            let start = result.length
            rows.append(GitDiffRenderRow(kind: kind, oldNumber: old, newNumber: new, marker: marker,
                                         utf16Start: start, isHunkStart: isHunkStart))
            let lineString = NSMutableAttributedString(string: text, attributes: attrs)
            for (range, highlight) in intraline where NSMaxRange(range) <= lineString.length {
                lineString.addAttribute(.backgroundColor, value: highlight, range: range)
            }
            result.append(lineString)
            result.append(NSAttributedString(string: "\n", attributes: attrs))
        }

        for file in files {
            if includeFileHeaders {
                appendAttributedRow(fileHeaderAttributed(file), kind: .fileHeader, isHunkStart: true)
            }
            if file.hunks.isEmpty, let notice = file.notice {
                appendRow(notice, attrs: noticeAttrs, kind: .notice)
                continue
            }
            for hunk in file.hunks {
                appendRow(hunk.header, attrs: hunkAttrs, kind: .hunkHeader, isHunkStart: true)
                let lines = hunk.lines
                var index = 0
                while index < lines.count {
                    let line = lines[index]
                    switch line.kind {
                    case .context:
                        appendRow(line.text, attrs: codeAttrs, kind: .context, old: line.oldLineNumber, new: line.newLineNumber)
                        index += 1
                    case .noNewline:
                        appendRow(line.text, attrs: noticeAttrs, kind: .notice)
                        index += 1
                    case .deletion, .addition:
                        var dels: [GitDiffLine] = []
                        var adds: [GitDiffLine] = []
                        while index < lines.count, lines[index].kind == .deletion {
                            dels.append(lines[index]); index += 1
                        }
                        while index < lines.count, lines[index].kind == .addition {
                            adds.append(lines[index]); index += 1
                        }
                        let paired = min(dels.count, adds.count)
                        var delHighlights: [[(NSRange, NSColor)]] = Array(repeating: [], count: dels.count)
                        var addHighlights: [[(NSRange, NSColor)]] = Array(repeating: [], count: adds.count)
                        for i in 0..<paired {
                            let spans = GitDiffParser.intralineSpans(old: dels[i].text, new: adds[i].text)
                            delHighlights[i] = spans.old.map { ($0, GitDiffColors.deletionHighlight) }
                            addHighlights[i] = spans.new.map { ($0, GitDiffColors.additionHighlight) }
                        }
                        for (i, d) in dels.enumerated() {
                            appendRow(d.text, attrs: codeAttrs, kind: .deletion, old: d.oldLineNumber, new: nil,
                                      marker: "−", intraline: delHighlights[i])
                        }
                        for (i, a) in adds.enumerated() {
                            appendRow(a.text, attrs: codeAttrs, kind: .addition, old: nil, new: a.newLineNumber,
                                      marker: "+", intraline: addHighlights[i])
                        }
                    }
                }
            }
            if !file.hunks.isEmpty, let notice = file.notice {
                appendRow(notice, attrs: noticeAttrs, kind: .notice)
            }
        }
        return BuiltDocument(attributed: result, rows: rows)
    }

    private func buildSplitContent(files: [GitDiffFile], includeFileHeaders: Bool) -> (BuiltDocument, BuiltDocument) {
        let splitRows = GitDiffParser.splitRows(for: files, includeFileHeaders: includeFileHeaders)
        let leftResult = NSMutableAttributedString()
        let rightResult = NSMutableAttributedString()
        var leftMeta: [GitDiffRenderRow] = []
        var rightMeta: [GitDiffRenderRow] = []

        let codeAttrs = baseAttributes(color: WorkspaceTheme.text)
        let hunkAttrs = baseAttributes(color: GitDiffColors.hunkText)
        let noticeAttrs = baseAttributes(color: WorkspaceTheme.muted)

        func appendSideAttributed(_ target: NSMutableAttributedString, meta: inout [GitDiffRenderRow],
                                  content: NSAttributedString, kind: GitDiffRenderRow.Kind,
                                  isHunkStart: Bool = false) {
            let start = target.length
            meta.append(GitDiffRenderRow(kind: kind, oldNumber: nil, newNumber: nil, marker: "",
                                         utf16Start: start, isHunkStart: isHunkStart))
            target.append(content)
            target.append(NSAttributedString(string: "\n", attributes: codeAttrs))
        }

        func appendSide(_ target: NSMutableAttributedString, meta: inout [GitDiffRenderRow],
                        text: String, attrs: [NSAttributedString.Key: Any], kind: GitDiffRenderRow.Kind,
                        old: Int? = nil, new: Int? = nil, marker: String = "",
                        isHunkStart: Bool = false, intraline: [(NSRange, NSColor)] = []) {
            let start = target.length
            meta.append(GitDiffRenderRow(kind: kind, oldNumber: old, newNumber: new, marker: marker,
                                         utf16Start: start, isHunkStart: isHunkStart))
            let lineString = NSMutableAttributedString(string: text, attributes: attrs)
            for (range, highlight) in intraline where NSMaxRange(range) <= lineString.length {
                lineString.addAttribute(.backgroundColor, value: highlight, range: range)
            }
            target.append(lineString)
            target.append(NSAttributedString(string: "\n", attributes: attrs))
        }

        for row in splitRows {
            switch row.kind {
            case .fileHeader(let file):
                let header = fileHeaderAttributed(file)
                appendSideAttributed(leftResult, meta: &leftMeta, content: header, kind: .fileHeader, isHunkStart: true)
                appendSideAttributed(rightResult, meta: &rightMeta, content: header, kind: .fileHeader, isHunkStart: true)
            case .hunkHeader(let header):
                appendSide(leftResult, meta: &leftMeta, text: header, attrs: hunkAttrs, kind: .hunkHeader, isHunkStart: true)
                appendSide(rightResult, meta: &rightMeta, text: header, attrs: hunkAttrs, kind: .hunkHeader, isHunkStart: true)
            case .notice(let message):
                appendSide(leftResult, meta: &leftMeta, text: message, attrs: noticeAttrs, kind: .notice)
                appendSide(rightResult, meta: &rightMeta, text: message, attrs: noticeAttrs, kind: .notice)
            case .pair(let left, let right, let leftSpans, let rightSpans):
                if let left {
                    let kind: GitDiffRenderRow.Kind = left.kind == .deletion ? .deletion : .context
                    let marker = left.kind == .deletion ? "−" : ""
                    appendSide(leftResult, meta: &leftMeta, text: left.text, attrs: codeAttrs, kind: kind,
                               old: left.oldLineNumber, marker: marker,
                               intraline: leftSpans.map { ($0, GitDiffColors.deletionHighlight) })
                } else {
                    appendSide(leftResult, meta: &leftMeta, text: "", attrs: codeAttrs, kind: .filler)
                }
                if let right {
                    let kind: GitDiffRenderRow.Kind = right.kind == .addition ? .addition : .context
                    let marker = right.kind == .addition ? "+" : ""
                    appendSide(rightResult, meta: &rightMeta, text: right.text, attrs: codeAttrs, kind: kind,
                               new: right.newLineNumber, marker: marker,
                               intraline: rightSpans.map { ($0, GitDiffColors.additionHighlight) })
                } else {
                    appendSide(rightResult, meta: &rightMeta, text: "", attrs: codeAttrs, kind: .filler)
                }
            }
        }
        return (BuiltDocument(attributed: leftResult, rows: leftMeta),
                BuiltDocument(attributed: rightResult, rows: rightMeta))
    }
}

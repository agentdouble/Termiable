import AppUI
import RemoteSSH
import KanbanModule
import AppKit

public enum RoleChartMode: Int, CaseIterable {
    case perBucket = 0
    case cumulative = 1
}

public struct RoleTokenSample: Equatable {
    public let timestamp: Date
    public let tokens: Int
    public let calls: Int
}

public struct RoleTokenSeries: Equatable {
    public let role: String
    public let totalTokens: Int
    public let totalCalls: Int
    public let totalCostUSD: Double
    public let samples: [RoleTokenSample]
    public let maxTokens: Int
    public let startDate: Date
    public let endDate: Date
}

public enum RoleTokenSeriesBuilder {
    /// Builds one chronological token series per role, sorted by descending total tokens.
    public static func build(
        from points: [SFUsagePoint],
        project: String?,
        mode: RoleChartMode
    ) -> [RoleTokenSeries] {
        let filtered: [SFUsagePoint]
        if let project, !project.isEmpty {
            let needle = project.lowercased()
            filtered = points.filter { $0.project.lowercased() == needle }
        } else {
            filtered = points
        }
        guard !filtered.isEmpty else { return [] }

        let sorted = filtered.sorted { $0.timestamp < $1.timestamp }
        let globalStart = sorted.first!.timestamp
        let globalEnd = sorted.last!.timestamp
        let span = max(0, globalEnd.timeIntervalSince(globalStart))
        let bucketSeconds = bucketInterval(forSpan: span)

        let byRole = Dictionary(grouping: sorted, by: \.role)
        var result: [RoleTokenSeries] = []
        result.reserveCapacity(byRole.count)

        for (role, rolePoints) in byRole {
            let totalTokens = rolePoints.reduce(0) { $0 + $1.totalTokens }
            let totalCalls = rolePoints.count
            let totalCost = rolePoints.reduce(0.0) { $0 + $1.costUSD }

            var samples: [RoleTokenSample] = []
            if bucketSeconds <= 0 || rolePoints.count <= 1 {
                var running = 0
                for p in rolePoints {
                    running += p.totalTokens
                    samples.append(RoleTokenSample(
                        timestamp: p.timestamp,
                        tokens: mode == .cumulative ? running : p.totalTokens,
                        calls: 1
                    ))
                }
            } else {
                let firstBucket = floor(globalStart.timeIntervalSince1970 / bucketSeconds) * bucketSeconds
                let lastBucket = floor(globalEnd.timeIntervalSince1970 / bucketSeconds) * bucketSeconds
                var sumsByBucket: [Double: (tokens: Int, calls: Int)] = [:]
                for p in rolePoints {
                    let key = floor(p.timestamp.timeIntervalSince1970 / bucketSeconds) * bucketSeconds
                    let existing = sumsByBucket[key] ?? (0, 0)
                    sumsByBucket[key] = (existing.tokens + p.totalTokens, existing.calls + 1)
                }

                // Walk every bucket across the shared timeline so roles share comparable x-axes.
                let bucketCount = max(1, Int(((lastBucket - firstBucket) / bucketSeconds).rounded()) + 1)
                var running = 0
                if bucketCount <= 120 {
                    for i in 0..<bucketCount {
                        let key = firstBucket + Double(i) * bucketSeconds
                        let entry = sumsByBucket[key] ?? (0, 0)
                        running += entry.tokens
                        samples.append(RoleTokenSample(
                            timestamp: Date(timeIntervalSince1970: key),
                            tokens: mode == .cumulative ? running : entry.tokens,
                            calls: entry.calls
                        ))
                    }
                } else {
                    for key in sumsByBucket.keys.sorted() {
                        let entry = sumsByBucket[key]!
                        running += entry.tokens
                        samples.append(RoleTokenSample(
                            timestamp: Date(timeIntervalSince1970: key),
                            tokens: mode == .cumulative ? running : entry.tokens,
                            calls: entry.calls
                        ))
                    }
                }
            }

            let maxTokens = max(1, samples.map(\.tokens).max() ?? 0)
            result.append(RoleTokenSeries(
                role: role,
                totalTokens: totalTokens,
                totalCalls: totalCalls,
                totalCostUSD: totalCost,
                samples: samples,
                maxTokens: maxTokens,
                startDate: samples.first?.timestamp ?? globalStart,
                endDate: samples.last?.timestamp ?? globalEnd
            ))
        }

        return result.sorted {
            if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
            return $0.role < $1.role
        }
    }

    private static func bucketInterval(forSpan span: TimeInterval) -> TimeInterval {
        if span < 1_800 { return 0 }              // < 30 min: plot per call
        if span <= 6 * 3_600 { return 1_800 }     // <= 6h: 30-min buckets
        if span <= 72 * 3_600 { return 3_600 }    // <= 3d: hourly buckets
        if span <= 14 * 86_400 { return 6 * 3_600 } // <= 14d: 6-hour buckets
        return 86_400                             // > 14d: daily buckets
    }
}

/// Grid of interactive per-role token evolution charts for SoftwareFactory Metrics.
public final class SoftwareFactoryRoleChartsView: NSStackView {
    private let modePill = SegmentedPill(
        [("Par période", nil), ("Cumulé", nil)],
        selected: 0,
        label: "Mode d'affichage des courbes"
    )
    private let gridStack = NSStackView()
    private var allPoints: [SFUsagePoint] = []
    private var selectedProject: String?
    private var mode: RoleChartMode = .perBucket
    private var columns = 2
    private var isLoading = false

    public private(set) var renderedSeries: [RoleTokenSeries] = []

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        setAccessibilityIdentifier("sf.metrics.roleCharts")

        let heading = WorkspaceTheme.heading("Évolution des tokens par rôle")
        modePill.onChange = { [weak self] idx in
            guard let self else { return }
            self.mode = RoleChartMode(rawValue: idx) ?? .perBucket
            self.rebuildGrid()
        }

        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        heading.translatesAutoresizingMaskIntoConstraints = false
        modePill.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(heading)
        headerRow.addSubview(modePill)
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor, constant: SettingsLayout.inset),
            heading.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: modePill.leadingAnchor, constant: -12),
            modePill.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            modePill.topAnchor.constraint(equalTo: headerRow.topAnchor),
            modePill.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor),
        ])
        addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

        gridStack.orientation = .vertical
        gridStack.alignment = .leading
        gridStack.spacing = 10
        gridStack.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(gridStack)
        gridStack.widthAnchor.constraint(equalTo: widthAnchor).isActive = true

        rebuildGrid()
    }

    public required init?(coder: NSCoder) { nil }

    public override func layout() {
        super.layout()
        let desired = bounds.width >= 580 ? 2 : 1
        if desired != columns, bounds.width > 0 {
            columns = desired
            rebuildGrid()
        }
    }

    public func setLoading(_ loading: Bool) {
        guard isLoading != loading else { return }
        isLoading = loading
        if allPoints.isEmpty { rebuildGrid() }
    }

    public func update(points: [SFUsagePoint], selectedProject: String?) {
        self.allPoints = points
        self.selectedProject = selectedProject
        self.isLoading = false
        rebuildGrid()
    }

    public func updateSelectedProject(_ selectedProject: String?) {
        guard self.selectedProject != selectedProject else { return }
        self.selectedProject = selectedProject
        rebuildGrid()
    }

    private func rebuildGrid() {
        for sub in gridStack.arrangedSubviews {
            gridStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let series = RoleTokenSeriesBuilder.build(from: allPoints, project: selectedProject, mode: mode)
        renderedSeries = series

        if series.isEmpty {
            let text = isLoading
                ? "Chargement de l'historique des tokens…"
                : "Aucun historique de tokens disponible."
            let card = NSView()
            WorkspaceTheme.fill(card, color: WorkspaceTheme.sidebar)
            WorkspaceTheme.setBorder(card, color: WorkspaceTheme.border)
            card.layer?.borderWidth = 1
            card.layer?.cornerRadius = 6
            let label = SFLayout.singleLineLabel(text, size: 12.5, color: WorkspaceTheme.muted)
            label.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                label.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -14),
                label.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
                label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            ])
            gridStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: gridStack.widthAnchor).isActive = true
            return
        }

        let cols = max(1, columns)
        var index = 0
        while index < series.count {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.alignment = .top
            row.spacing = 10
            row.translatesAutoresizingMaskIntoConstraints = false

            for col in 0..<cols {
                let itemIndex = index + col
                if itemIndex < series.count {
                    let s = series[itemIndex]
                    let card = RoleTokenChartCard(series: s, color: Self.color(for: s.role, index: itemIndex))
                    row.addArrangedSubview(card)
                } else {
                    let spacer = NSView()
                    spacer.translatesAutoresizingMaskIntoConstraints = false
                    row.addArrangedSubview(spacer)
                }
            }
            gridStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: gridStack.widthAnchor).isActive = true
            index += cols
        }
    }

    private static let paletteHex: [(night: UInt32, day: UInt32)] = [
        (0xff8204, 0xfa500f), // solar orange
        (0x55b3fb, 0x0074d9), // cobalt
        (0x5fd38d, 0x1d7a42), // emerald
        (0xffaf01, 0xc97b00), // amber
        (0xc99cf4, 0x7a3eb1), // violet
        (0x56d3c8, 0x0f717a), // teal
        (0xff6542, 0xd93018), // vermilion
    ]

    public static func color(for role: String, index: Int) -> NSColor {
        let pair = paletteHex[index % paletteHex.count]
        return NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? pair.night : pair.day
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1
            )
        }
    }
}

private final class RoleTokenChartCard: NSView {
    private let series: RoleTokenSeries
    private let color: NSColor
    private let readout = SFLayout.singleLineLabel("", size: 11, color: WorkspaceTheme.muted)
    private let canvas: RoleTokenSparklineCanvas
    private let defaultSummary: String

    init(series: RoleTokenSeries, color: NSColor) {
        self.series = series
        self.color = color
        self.canvas = RoleTokenSparklineCanvas(series: series, lineColor: color)
        let tok = SoftwareFactoryActivitySectionView.formatCompact(series.totalTokens)
        let callWord = series.totalCalls == 1 ? "appel" : "appels"
        self.defaultSummary = "\(tok) tok · \(series.totalCalls) \(callWord)"
        super.init(frame: .zero)

        WorkspaceTheme.fill(self, color: WorkspaceTheme.sidebar)
        WorkspaceTheme.setBorder(self, color: WorkspaceTheme.border)
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        let dot = NSView()
        WorkspaceTheme.fill(dot, color: color)
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false

        let title = SFLayout.singleLineLabel(series.role, size: 12.5, color: WorkspaceTheme.text, weight: .semibold)
        readout.font = WorkspaceTheme.mono(10.5, weight: .medium)
        readout.alignment = .right
        readout.stringValue = defaultSummary

        let divider = NSView()
        WorkspaceTheme.fill(divider, color: WorkspaceTheme.border)
        divider.translatesAutoresizingMaskIntoConstraints = false

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.onHover = { [weak self] sample in
            guard let self else { return }
            if let sample {
                let dateText = Self.hoverDateFormatter.string(from: sample.timestamp)
                let tokText = SoftwareFactoryActivitySectionView.formatCompact(sample.tokens)
                self.readout.stringValue = "\(dateText) · \(tokText) tok"
                self.readout.textColor = WorkspaceTheme.text
            } else {
                self.readout.stringValue = self.defaultSummary
                self.readout.textColor = WorkspaceTheme.muted
            }
        }

        for child in [dot, title, readout, divider, canvas] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),

            title.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            title.trailingAnchor.constraint(lessThanOrEqualTo: readout.leadingAnchor, constant: -8),

            readout.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            readout.centerYAnchor.constraint(equalTo: title.centerYAnchor),

            divider.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            canvas.topAnchor.constraint(equalTo: divider.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
            canvas.heightAnchor.constraint(equalToConstant: 118),
        ])
    }

    required init?(coder: NSCoder) { nil }

    private static let hoverDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "d MMM HH:mm"
        return f
    }()
}

private final class RoleTokenSparklineCanvas: NSView {
    private let series: RoleTokenSeries
    private let lineColor: NSColor
    var onHover: ((RoleTokenSample?) -> Void)?

    private var hoveredIndex: Int? {
        didSet {
            if oldValue != hoveredIndex {
                needsDisplay = true
                onHover?(hoveredIndex.flatMap { series.samples.indices.contains($0) ? series.samples[$0] : nil })
            }
        }
    }
    private var tracking: NSTrackingArea?

    private let plotInsets = NSEdgeInsets(top: 12, left: 12, bottom: 22, right: 44)

    init(series: RoleTokenSeries, lineColor: NSColor) {
        self.series = series
        self.lineColor = lineColor
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
            owner: self
        )
        tracking = area
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let plot = plotRect
        guard plot.width > 1, !series.samples.isEmpty else { hoveredIndex = nil; return }
        if series.samples.count == 1 {
            hoveredIndex = 0
            return
        }
        let clampedX = min(max(local.x, plot.minX), plot.maxX)
        let fraction = (clampedX - plot.minX) / plot.width
        let idx = Int((fraction * CGFloat(series.samples.count - 1)).rounded())
        hoveredIndex = min(max(0, idx), series.samples.count - 1)
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private var plotRect: NSRect {
        NSRect(
            x: plotInsets.left,
            y: plotInsets.bottom,
            width: max(1, bounds.width - plotInsets.left - plotInsets.right),
            height: max(1, bounds.height - plotInsets.top - plotInsets.bottom)
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let plot = plotRect
        guard plot.width > 4, plot.height > 4 else { return }

        // Subtle canvas fill inside the plot card body
        WorkspaceTheme.canvas.setFill()
        bounds.fill()

        let axisAttrs: [NSAttributedString.Key: Any] = [
            .font: WorkspaceTheme.mono(9, weight: .regular),
            .foregroundColor: WorkspaceTheme.muted,
        ]

        // Horizontal gridlines (0%, 50%, 100%)
        let gridStroke = WorkspaceTheme.border.withAlphaComponent(0.75).cgColor
        let tickFractions: [Double] = [0.0, 0.5, 1.0]
        ctx.saveGState()
        ctx.setStrokeColor(gridStroke)
        ctx.setLineWidth(1)
        for (i, fraction) in tickFractions.enumerated() {
            let y = (plot.minY + plot.height * CGFloat(fraction)).rounded() + 0.5
            ctx.beginPath()
            if i == 1 { ctx.setLineDash(phase: 0, lengths: [3, 3]) }
            else { ctx.setLineDash(phase: 0, lengths: []) }
            ctx.move(to: CGPoint(x: plot.minX, y: y))
            ctx.addLine(to: CGPoint(x: plot.maxX, y: y))
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Right-hand Y-axis labels
        for fraction in tickFractions {
            let y = (plot.minY + plot.height * CGFloat(fraction)).rounded() + 0.5
            let val = Int((Double(series.maxTokens) * fraction).rounded())
            let label = (val == 0 ? "0" : SoftwareFactoryActivitySectionView.formatCompact(val)) as NSString
            let size = label.size(withAttributes: axisAttrs)
            label.draw(
                at: NSPoint(x: plot.maxX + 6, y: y - size.height / 2),
                withAttributes: axisAttrs
            )
        }

        // X-axis date ticks (start and end, or single centered label for 1 point)
        let span = series.endDate.timeIntervalSince(series.startDate)
        let formatter = span <= 48 * 3_600 ? Self.shortHourFormatter : Self.shortDayFormatter
        let startLabel = formatter.string(from: series.startDate) as NSString
        let endLabel = formatter.string(from: series.endDate) as NSString
        let startSize = startLabel.size(withAttributes: axisAttrs)
        let endSize = endLabel.size(withAttributes: axisAttrs)
        if series.samples.count <= 1 || startLabel == endLabel {
            startLabel.draw(at: NSPoint(x: plot.midX - startSize.width / 2, y: 5), withAttributes: axisAttrs)
        } else {
            startLabel.draw(at: NSPoint(x: plot.minX, y: 5), withAttributes: axisAttrs)
            if plot.width > startSize.width + endSize.width + 24 {
                endLabel.draw(at: NSPoint(x: plot.maxX - endSize.width, y: 5), withAttributes: axisAttrs)
            }
        }

        // Compute point coordinates
        let samples = series.samples
        guard !samples.isEmpty else { return }
        let coords: [CGPoint] = samples.enumerated().map { idx, sample in
            let x: CGFloat
            if samples.count == 1 {
                x = plot.midX
            } else {
                x = plot.minX + plot.width * CGFloat(idx) / CGFloat(samples.count - 1)
            }
            let ratio = CGFloat(sample.tokens) / CGFloat(max(1, series.maxTokens))
            let y = plot.minY + plot.height * min(1, max(0, ratio))
            return CGPoint(x: x, y: y)
        }

        let resolvedLine = lineColor.cgColor

        if coords.count >= 2 {
            // Subtle vertical area gradient under the line
            ctx.saveGState()
            let areaPath = CGMutablePath()
            areaPath.move(to: CGPoint(x: coords[0].x, y: plot.minY))
            for pt in coords { areaPath.addLine(to: pt) }
            areaPath.addLine(to: CGPoint(x: coords.last!.x, y: plot.minY))
            areaPath.closeSubpath()
            ctx.addPath(areaPath)
            ctx.clip()

            let topColor = lineColor.withAlphaComponent(0.18).cgColor
            let bottomColor = lineColor.withAlphaComponent(0.0).cgColor
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [topColor, bottomColor] as CFArray,
                locations: [0, 1]
            ) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: plot.midX, y: plot.maxY),
                    end: CGPoint(x: plot.midX, y: plot.minY),
                    options: []
                )
            }
            ctx.restoreGState()

            // Crisp curve line
            ctx.saveGState()
            ctx.setStrokeColor(resolvedLine)
            ctx.setLineWidth(1.75)
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: coords[0])
            for pt in coords.dropFirst() { ctx.addLine(to: pt) }
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Small dots when few points or single point
        if coords.count <= 24 {
            ctx.saveGState()
            ctx.setFillColor(resolvedLine)
            for pt in coords {
                ctx.fillEllipse(in: CGRect(x: pt.x - 2, y: pt.y - 2, width: 4, height: 4))
            }
            ctx.restoreGState()
        }

        // Hover crosshair + snapped highlight dot
        if let idx = hoveredIndex, coords.indices.contains(idx) {
            let pt = coords[idx]
            ctx.saveGState()
            ctx.setStrokeColor(WorkspaceTheme.muted.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [2, 2])
            ctx.move(to: CGPoint(x: pt.x.rounded() + 0.5, y: plot.minY))
            ctx.addLine(to: CGPoint(x: pt.x.rounded() + 0.5, y: plot.maxY))
            ctx.strokePath()

            ctx.setLineDash(phase: 0, lengths: [])
            ctx.setFillColor(WorkspaceTheme.canvas.cgColor)
            ctx.fillEllipse(in: CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9))
            ctx.setStrokeColor(resolvedLine)
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: CGRect(x: pt.x - 3.5, y: pt.y - 3.5, width: 7, height: 7))
            ctx.restoreGState()
        }
    }

    private static let shortHourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "d MMM HH'h'"
        return f
    }()

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "d MMM"
        return f
    }()
}

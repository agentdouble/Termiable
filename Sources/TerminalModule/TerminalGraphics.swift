import AppUI
import AgentsCore
import CoreGraphics
import TerminalCore

/// Pixel-aligned vector rendering for block elements, box drawing, and underline styles.
public enum TerminalGraphics {
    /// Draws block elements (`U+2580...U+259F`) and box drawing (`U+2500...U+257F`) seamlessly
    /// across cell boundaries. Returns `true` if the glyph was drawn.
    public static func drawSymbol(_ text: String, color: CGColor, in rect: CGRect, context: CGContext) -> Bool {
        var iterator = text.unicodeScalars.makeIterator()
        guard let scalar = iterator.next(), iterator.next() == nil else { return false }
        let value = scalar.value
        if (0x2580...0x259f).contains(value) {
            return drawBlockElement(value, in: rect, context: context)
        }
        if (0x2500...0x257f).contains(value) {
            return drawBoxDrawing(value, color: color, in: rect, context: context)
        }
        return false
    }

    public static func drawUnderline(_ style: UnderlineStyle, color: CGColor, in rect: CGRect, context: CGContext) {
        let y = rect.minY + 2
        switch style {
        case .none:
            return
        case .single:
            context.fill(CGRect(x: rect.minX, y: y, width: rect.width, height: 1))
        case .double:
            context.fill(CGRect(x: rect.minX, y: rect.minY + 1, width: rect.width, height: 1))
            context.fill(CGRect(x: rect.minX, y: rect.minY + 3, width: rect.width, height: 1))
        case .dotted:
            var x = rect.minX
            while x < rect.maxX {
                context.fill(CGRect(x: x, y: y, width: min(1, rect.maxX - x), height: 1))
                x += 2
            }
        case .dashed:
            var x = rect.minX
            while x < rect.maxX {
                context.fill(CGRect(x: x, y: y, width: min(3, rect.maxX - x), height: 1))
                x += 5
            }
        case .curly:
            context.saveGState()
            defer { context.restoreGState() }
            context.setStrokeColor(color)
            context.setLineWidth(1)
            let midY = rect.minY + 2.5
            let amp: CGFloat = 1.25
            let halfWave: CGFloat = 2
            context.beginPath()
            context.move(to: CGPoint(x: rect.minX, y: midY))
            var x = rect.minX
            var up = true
            while x < rect.maxX {
                let nextX = min(x + halfWave, rect.maxX)
                let ctrlX = (x + nextX) / 2
                context.addQuadCurve(to: CGPoint(x: nextX, y: midY),
                                     control: CGPoint(x: ctrlX, y: up ? midY + amp : midY - amp))
                x = nextX
                up.toggle()
            }
            context.strokePath()
        }
    }

    // MARK: - Block Elements (U+2580..U+259F)

    private static func drawBlockElement(_ code: UInt32, in rect: CGRect, context: CGContext) -> Bool {
        let x = rect.minX, y = rect.minY, w = rect.width, h = rect.height
        let hw = w / 2, hh = h / 2
        switch code {
        case 0x2580: // ▀ upper half
            context.fill(CGRect(x: x, y: y + hh, width: w, height: h - hh))
        case 0x2581...0x2588: // ▁..█ lower 1/8..8/8
            let frac = CGFloat(code - 0x2580) / 8
            context.fill(CGRect(x: x, y: y, width: w, height: (h * frac).rounded(.up)))
        case 0x2589...0x258f: // ▉..▏ left 7/8..1/8
            let frac = CGFloat(0x2590 - code) / 8
            context.fill(CGRect(x: x, y: y, width: (w * frac).rounded(.up), height: h))
        case 0x2590: // ▐ right half
            context.fill(CGRect(x: x + hw, y: y, width: w - hw, height: h))
        case 0x2591, 0x2592, 0x2593: // ░ ▒ ▓ shades
            let shade: CGFloat = code == 0x2591 ? 0.25 : (code == 0x2592 ? 0.5 : 0.75)
            context.saveGState()
            context.setAlpha(shade)
            context.fill(rect)
            context.restoreGState()
        case 0x2594: // ▔ upper 1/8
            let top = (h / 8).rounded(.up)
            context.fill(CGRect(x: x, y: y + h - top, width: w, height: top))
        case 0x2595: // ▕ right 1/8
            let right = (w / 8).rounded(.up)
            context.fill(CGRect(x: x + w - right, y: y, width: right, height: h))
        case 0x2596...0x259f: // quadrants ▖..▟
            let mask = quadrantMasks[Int(code - 0x2596)]
            if mask & 1 != 0 { context.fill(CGRect(x: x, y: y + hh, width: hw, height: h - hh)) }      // upper-left
            if mask & 2 != 0 { context.fill(CGRect(x: x + hw, y: y + hh, width: w - hw, height: h - hh)) } // upper-right
            if mask & 4 != 0 { context.fill(CGRect(x: x, y: y, width: hw, height: hh)) }              // lower-left
            if mask & 8 != 0 { context.fill(CGRect(x: x + hw, y: y, width: w - hw, height: hh)) }     // lower-right
        default:
            return false
        }
        return true
    }

    // Bitmask: 1=UL, 2=UR, 4=LL, 8=LR
    private static let quadrantMasks: [UInt8] = [
        4,          // 2596 ▖ LL
        8,          // 2597 ▗ LR
        1,          // 2598 ▘ UL
        1 | 4 | 8,  // 2599 ▙ UL+LL+LR
        1 | 8,      // 259A ▚ UL+LR
        1 | 2 | 4,  // 259B ▛ UL+UR+LL
        1 | 2 | 8,  // 259C ▜ UL+UR+LR
        2,          // 259D ▝ UR
        2 | 4,      // 259E ▞ UR+LL
        2 | 4 | 8,  // 259F ▟ UR+LL+LR
    ]

    // MARK: - Box Drawing (U+2500..U+257F)

    private enum Stroke: UInt8 { case none, light, heavy, double }

    private static func drawBoxDrawing(_ code: UInt32, color: CGColor, in rect: CGRect, context: CGContext) -> Bool {
        let cx = floor(rect.midX)
        let cy = floor(rect.midY)

        // Rounded corners ╭ ╮ ╯ ╰
        if (0x256d...0x2570).contains(code) {
            drawRoundedCorner(code, color: color, in: rect, cx: cx + 0.5, cy: cy + 0.5, context: context)
            return true
        }
        // Diagonals ╱ ╲ ╳
        if (0x2571...0x2573).contains(code) {
            context.saveGState()
            defer { context.restoreGState() }
            context.setStrokeColor(color)
            context.setLineWidth(1)
            if code == 0x2571 || code == 0x2573 {
                context.move(to: CGPoint(x: rect.minX, y: rect.minY))
                context.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            }
            if code == 0x2572 || code == 0x2573 {
                context.move(to: CGPoint(x: rect.minX, y: rect.maxY))
                context.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            }
            context.strokePath()
            return true
        }
        // Dashed horizontal / vertical lines
        if let dashed = drawDashed(code, in: rect, cx: cx, cy: cy, context: context) {
            return dashed
        }

        guard let arms = boxArms(for: code) else { return false }
        drawArms(arms.left, arms.right, arms.up, arms.down, in: rect, cx: cx, cy: cy, context: context)
        return true
    }

    private static func drawRoundedCorner(_ code: UInt32, color: CGColor, in rect: CGRect, cx: CGFloat, cy: CGFloat, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(color)
        context.setLineWidth(1)
        let start: CGPoint
        let end: CGPoint
        switch code {
        case 0x256d: // ╭ right + down
            start = CGPoint(x: rect.maxX, y: cy)
            end = CGPoint(x: cx, y: rect.minY)
        case 0x256e: // ╮ left + down
            start = CGPoint(x: rect.minX, y: cy)
            end = CGPoint(x: cx, y: rect.minY)
        case 0x256f: // ╯ left + up
            start = CGPoint(x: rect.minX, y: cy)
            end = CGPoint(x: cx, y: rect.maxY)
        default: // 2570 ╰ right + up
            start = CGPoint(x: rect.maxX, y: cy)
            end = CGPoint(x: cx, y: rect.maxY)
        }
        let radius = min(rect.width, rect.height) * 0.45
        context.move(to: start)
        context.addArc(tangent1End: CGPoint(x: cx, y: cy), tangent2End: end, radius: radius)
        context.addLine(to: end)
        context.strokePath()
    }

    private static func drawDashed(_ code: UInt32, in rect: CGRect, cx: CGFloat, cy: CGFloat, context: CGContext) -> Bool? {
        let count: Int
        let horizontal: Bool
        let heavy: Bool
        switch code {
        case 0x2504: (count, horizontal, heavy) = (3, true, false)
        case 0x2505: (count, horizontal, heavy) = (3, true, true)
        case 0x2506: (count, horizontal, heavy) = (3, false, false)
        case 0x2507: (count, horizontal, heavy) = (3, false, true)
        case 0x2508: (count, horizontal, heavy) = (4, true, false)
        case 0x2509: (count, horizontal, heavy) = (4, true, true)
        case 0x250a: (count, horizontal, heavy) = (4, false, false)
        case 0x250b: (count, horizontal, heavy) = (4, false, true)
        case 0x254c: (count, horizontal, heavy) = (2, true, false)
        case 0x254d: (count, horizontal, heavy) = (2, true, true)
        case 0x254e: (count, horizontal, heavy) = (2, false, false)
        case 0x254f: (count, horizontal, heavy) = (2, false, true)
        default: return nil
        }
        let thickness: CGFloat = heavy ? 2 : 1
        let span = horizontal ? rect.width : rect.height
        let step = span / CGFloat(count)
        let dash = max(1, (step * 0.6).rounded())
        for index in 0..<count {
            let offset = CGFloat(index) * step
            if horizontal {
                context.fill(CGRect(x: rect.minX + offset, y: cy, width: dash, height: thickness))
            } else {
                context.fill(CGRect(x: cx, y: rect.minY + offset, width: thickness, height: dash))
            }
        }
        return true
    }

    private static func drawArms(_ left: Stroke, _ right: Stroke, _ up: Stroke, _ down: Stroke,
                                 in rect: CGRect, cx: CGFloat, cy: CGFloat, context: CGContext) {
        let x0 = rect.minX, x1 = rect.maxX, y0 = rect.minY, y1 = rect.maxY
        let maxV = max(up == .heavy ? 2 : (up == .none ? 0 : 1), down == .heavy ? 2 : (down == .none ? 0 : 1))
        let maxH = max(left == .heavy ? 2 : (left == .none ? 0 : 1), right == .heavy ? 2 : (right == .none ? 0 : 1))
        let halfV = CGFloat(max(1, maxV))
        let halfH = CGFloat(max(1, maxH))

        func hBar(from start: CGFloat, to end: CGFloat, stroke: Stroke) {
            switch stroke {
            case .none: break
            case .light: context.fill(CGRect(x: start, y: cy, width: end - start, height: 1))
            case .heavy: context.fill(CGRect(x: start, y: cy - 0.5, width: end - start, height: 2))
            case .double:
                context.fill(CGRect(x: start, y: cy - 1.5, width: end - start, height: 1))
                context.fill(CGRect(x: start, y: cy + 1.5, width: end - start, height: 1))
            }
        }

        func vBar(from start: CGFloat, to end: CGFloat, stroke: Stroke) {
            switch stroke {
            case .none: break
            case .light: context.fill(CGRect(x: cx, y: start, width: 1, height: end - start))
            case .heavy: context.fill(CGRect(x: cx - 0.5, y: start, width: 2, height: end - start))
            case .double:
                context.fill(CGRect(x: cx - 1.5, y: start, width: 1, height: end - start))
                context.fill(CGRect(x: cx + 1.5, y: start, width: 1, height: end - start))
            }
        }

        if left != .none { hBar(from: x0, to: cx + (left == .double ? 1.5 : halfV * 0.5), stroke: left) }
        if right != .none { hBar(from: cx - (right == .double ? 1.5 : 0), to: x1, stroke: right) }
        if down != .none { vBar(from: y0, to: cy + (down == .double ? 1.5 : halfH * 0.5), stroke: down) }
        if up != .none { vBar(from: cy - (up == .double ? 1.5 : 0), to: y1, stroke: up) }
    }

    private static func boxArms(for code: UInt32) -> (left: Stroke, right: Stroke, up: Stroke, down: Stroke)? {
        let n = Stroke.none, l = Stroke.light, h = Stroke.heavy, d = Stroke.double
        switch code {
        case 0x2500: return (l, l, n, n) // ─
        case 0x2501: return (h, h, n, n) // ━
        case 0x2502: return (n, n, l, l) // │
        case 0x2503: return (n, n, h, h) // ┃
        case 0x250c: return (n, l, n, l) // ┌
        case 0x250d: return (n, h, n, l) // ┍
        case 0x250e: return (n, l, n, h) // ┎
        case 0x250f: return (n, h, n, h) // ┏
        case 0x2510: return (l, n, n, l) // ┐
        case 0x2511: return (h, n, n, l) // ┑
        case 0x2512: return (l, n, n, h) // ┒
        case 0x2513: return (h, n, n, h) // ┓
        case 0x2514: return (n, l, l, n) // └
        case 0x2515: return (n, h, l, n) // ┕
        case 0x2516: return (n, l, h, n) // ┖
        case 0x2517: return (n, h, h, n) // ┗
        case 0x2518: return (l, n, l, n) // ┘
        case 0x2519: return (h, n, l, n) // ┙
        case 0x251a: return (l, n, h, n) // ┚
        case 0x251b: return (h, n, h, n) // ┛
        case 0x251c: return (n, l, l, l) // ├
        case 0x251d: return (n, h, l, l) // ┝
        case 0x251e: return (n, l, h, l) // ┞
        case 0x251f: return (n, l, l, h) // ┟
        case 0x2520: return (n, l, h, h) // ┠
        case 0x2521: return (n, h, h, l) // ┡
        case 0x2522: return (n, h, l, h) // ┢
        case 0x2523: return (n, h, h, h) // ┣
        case 0x2524: return (l, n, l, l) // ┤
        case 0x2525: return (h, n, l, l) // ┥
        case 0x2526: return (l, n, h, l) // ┦
        case 0x2527: return (l, n, l, h) // ┧
        case 0x2528: return (l, n, h, h) // ┨
        case 0x2529: return (h, n, h, l) // ┩
        case 0x252a: return (h, n, l, h) // ┪
        case 0x252b: return (h, n, h, h) // ┫
        case 0x252c: return (l, l, n, l) // ┬
        case 0x252d: return (h, l, n, l) // ┭
        case 0x252e: return (l, h, n, l) // ┮
        case 0x252f: return (h, h, n, l) // ┯
        case 0x2530: return (l, l, n, h) // ┰
        case 0x2531: return (h, l, n, h) // ┱
        case 0x2532: return (l, h, n, h) // ┲
        case 0x2533: return (h, h, n, h) // ┳
        case 0x2534: return (l, l, l, n) // ┴
        case 0x2535: return (h, l, l, n) // ┵
        case 0x2536: return (l, h, l, n) // ┶
        case 0x2537: return (h, h, l, n) // ┷
        case 0x2538: return (l, l, h, n) // ┸
        case 0x2539: return (h, l, h, n) // ┹
        case 0x253a: return (l, h, h, n) // ┺
        case 0x253b: return (h, h, h, n) // ┻
        case 0x253c: return (l, l, l, l) // ┼
        case 0x253d: return (h, l, l, l) // ┽
        case 0x253e: return (l, h, l, l) // ┾
        case 0x253f: return (h, h, l, l) // ┿
        case 0x2540: return (l, l, h, l) // ╀
        case 0x2541: return (l, l, l, h) // ╁
        case 0x2542: return (l, l, h, h) // ╂
        case 0x2543: return (h, l, h, l) // ╃
        case 0x2544: return (l, h, h, l) // ╄
        case 0x2545: return (h, l, l, h) // ╅
        case 0x2546: return (l, h, l, h) // ╆
        case 0x2547: return (h, h, h, l) // ╇
        case 0x2548: return (h, h, l, h) // ╈
        case 0x2549: return (h, l, h, h) // ╉
        case 0x254a: return (l, h, h, h) // ╊
        case 0x254b: return (h, h, h, h) // ╋
        case 0x2550: return (d, d, n, n) // ═
        case 0x2551: return (n, n, d, d) // ║
        case 0x2552: return (n, d, n, l) // ╒
        case 0x2553: return (n, l, n, d) // ╓
        case 0x2554: return (n, d, n, d) // ╔
        case 0x2555: return (d, n, n, l) // ╕
        case 0x2556: return (l, n, n, d) // ╖
        case 0x2557: return (d, n, n, d) // ╗
        case 0x2558: return (n, d, l, n) // ╘
        case 0x2559: return (n, l, d, n) // ╙
        case 0x255a: return (n, d, d, n) // ╚
        case 0x255b: return (d, n, l, n) // ╛
        case 0x255c: return (l, n, d, n) // ╜
        case 0x255d: return (d, n, d, n) // ╝
        case 0x255e: return (n, d, l, l) // ╞
        case 0x255f: return (n, l, d, d) // ╟
        case 0x2560: return (n, d, d, d) // ╠
        case 0x2561: return (d, n, l, l) // ╡
        case 0x2562: return (l, n, d, d) // ╢
        case 0x2563: return (d, n, d, d) // ╣
        case 0x2564: return (d, d, n, l) // ╤
        case 0x2565: return (l, l, n, d) // ╥
        case 0x2566: return (d, d, n, d) // ╦
        case 0x2567: return (d, d, l, n) // ╧
        case 0x2568: return (l, l, d, n) // ╨
        case 0x2569: return (d, d, d, n) // ╩
        case 0x256a: return (d, d, l, l) // ╪
        case 0x256b: return (l, l, d, d) // ╫
        case 0x256c: return (d, d, d, d) // ╬
        case 0x2574: return (l, n, n, n) // ╴
        case 0x2575: return (n, n, l, n) // ╵
        case 0x2576: return (n, l, n, n) // ╶
        case 0x2577: return (n, n, n, l) // ╷
        case 0x2578: return (h, n, n, n) // ╸
        case 0x2579: return (n, n, h, n) // ╹
        case 0x257a: return (n, h, n, n) // ╺
        case 0x257b: return (n, n, n, h) // ╻
        case 0x257c: return (l, h, n, n) // ╼
        case 0x257d: return (n, n, l, h) // ╽
        case 0x257e: return (h, l, n, n) // ╾
        case 0x257f: return (n, n, h, l) // ╿
        default: return nil
        }
    }
}

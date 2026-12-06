import AppKit

// Generates the Termiable Monolith app icon (macOS .iconset or iOS 1024x1024 PNG).
// Usage:
//   make-icon <prod|dev> <output.iconset>
//   make-icon --ios <prod|dev> <output.png>
let arguments = CommandLine.arguments
let isIOS = arguments.count >= 4 && arguments[1] == "--ios"
let channel = isIOS ? arguments[2] : arguments[1]
let outputPath = isIOS ? arguments[3] : arguments[2]
let isProd = channel == "prod"
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        colorSpace: rgb,
        components: [
            CGFloat((hex >> 16) & 0xff) / 255,
            CGFloat((hex >> 8) & 0xff) / 255,
            CGFloat(hex & 0xff) / 255,
            alpha,
        ]
    )!
}

func makeLinearGradient(_ colors: [CGColor], locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: locations)!
}

func drawMonolithIcon(in context: CGContext, size: Int, fullBleed: Bool) {
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)

    let tile = fullBleed ? CGRect(x: 0, y: 0, width: 1024, height: 1024) : CGRect(x: 88, y: 88, width: 848, height: 848)
    let cornerRadius: CGFloat = fullBleed ? 0 : 192
    let tilePath = fullBleed
        ? CGPath(rect: tile, transform: nil)
        : CGPath(roundedRect: tile, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Soft natural Apple Dock shadow for macOS tile
    if !fullBleed {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: srgb(0x000000, alpha: 0.28))
        context.setFillColor(isProd ? srgb(0xfa500f) : srgb(0x111115))
        context.addPath(tilePath)
        context.fillPath()
        context.restoreGState()
    }

    context.saveGState()
    context.addPath(tilePath)
    context.clip()

    // 1. Tile surface:
    //    Prod = Vibrant Solar Flame Orange (#FF8C00 -> #FA4606)
    //    Dev  = Deep Carbon Obsidian (#1B1B21 -> #0E0E12)
    let bgGradient = isProd
        ? makeLinearGradient([srgb(0xff8c00), srgb(0xff6b04), srgb(0xfa4606)], locations: [0, 0.52, 1])
        : makeLinearGradient([srgb(0x1d1d24), srgb(0x131318), srgb(0x0c0c10)], locations: [0, 0.55, 1])
    context.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: tile.midX, y: tile.maxY),
        end: CGPoint(x: tile.midX, y: tile.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle top ambient sheen for tactile OS surface depth
    let sheen = makeLinearGradient(
        [srgb(0xffffff, alpha: isProd ? 0.14 : 0.07), srgb(0xffffff, alpha: 0)],
        locations: [0, 1]
    )
    context.drawLinearGradient(
        sheen,
        start: CGPoint(x: tile.midX, y: tile.maxY),
        end: CGPoint(x: tile.midX, y: tile.maxY - tile.height * 0.38),
        options: []
    )

    // 2. Sculpted Monolith T Emblem (exact two-piece geometric reduction)
    let markScale = fullBleed ? 1.12 : 1.0
    let centerX = tile.midX
    let centerY = tile.midY + (isProd ? 6 : 24)

    context.saveGState()
    context.translateBy(x: centerX, y: centerY)
    context.scaleBy(x: markScale, y: markScale)

    // Top horizontal beam
    let barWidth: CGFloat = 508
    let barHeight: CGFloat = 132
    let barBottomY: CGFloat = 94
    let topBar = CGRect(x: -barWidth / 2, y: barBottomY, width: barWidth, height: barHeight)

    // Offset beveled vertical monolith parallelogram directly beneath the crossbar
    // Top-right vertex meets the bottom edge of the top bar cleanly; parallel ~32° bevels top & bottom.
    let stemLeftX: CGFloat = -74
    let stemRightX: CGFloat = 74
    let bevelDrop: CGFloat = 86
    let stemHeight: CGFloat = 240

    let monolithPath = CGMutablePath()
    monolithPath.addRect(topBar)
    monolithPath.move(to: CGPoint(x: stemRightX, y: barBottomY))
    monolithPath.addLine(to: CGPoint(x: stemLeftX, y: barBottomY - bevelDrop))
    monolithPath.addLine(to: CGPoint(x: stemLeftX, y: barBottomY - bevelDrop - stemHeight))
    monolithPath.addLine(to: CGPoint(x: stemRightX, y: barBottomY - stemHeight))
    monolithPath.closeSubpath()

    // Soft tactile elevation shadow behind emblem
    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -8),
        blur: 20,
        color: isProd ? srgb(0x9a2200, alpha: 0.22) : srgb(0xfa500f, alpha: 0.28)
    )
    context.addPath(monolithPath)
    context.setFillColor(isProd ? srgb(0xfafaf4) : srgb(0xff7a04))
    context.fillPath()
    context.restoreGState()

    // Crisp fill on emblem (warm alabaster in Prod, solar orange gradient in Dev)
    context.saveGState()
    context.addPath(monolithPath)
    context.clip()
    let markGrad = isProd
        ? makeLinearGradient([srgb(0xfdfcf8), srgb(0xf6f5ee)], locations: [0, 1])
        : makeLinearGradient([srgb(0xff9a0e), srgb(0xff7404), srgb(0xfa4d0b)], locations: [0, 0.5, 1])
    context.drawLinearGradient(
        markGrad,
        start: CGPoint(x: 0, y: barBottomY + barHeight),
        end: CGPoint(x: 0, y: barBottomY - bevelDrop - stemHeight),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    context.restoreGState()

    context.restoreGState()

    // 3. Minimal "DEV" pill badge on Dev build only
    if !isProd {
        let badgeW: CGFloat = 156
        let badgeH: CGFloat = 46
        let badgeRect = CGRect(x: tile.midX - badgeW / 2, y: tile.minY + (fullBleed ? 70 : 52), width: badgeW, height: badgeH)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        context.saveGState()
        context.addPath(badgePath)
        context.setFillColor(srgb(0xffffff, alpha: 0.09))
        context.fillPath()
        context.addPath(badgePath)
        context.setStrokeColor(srgb(0xffffff, alpha: 0.16))
        context.setLineWidth(2)
        context.strokePath()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 26, weight: .bold),
            .foregroundColor: NSColor(cgColor: srgb(0xfafaf4))!,
            .kern: 4.0,
        ]
        let text = NSAttributedString(string: "DEV", attributes: attrs)
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textMatrix = .identity
        context.textPosition = CGPoint(
            x: badgeRect.midX - bounds.width / 2 - bounds.minX,
            y: badgeRect.midY - bounds.height / 2 - bounds.minY
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }

    context.restoreGState()

    // 4. Crisp Apple-style specular glass rim around macOS squircle
    if !fullBleed {
        let strokeRect = tile.insetBy(dx: 2, dy: 2)
        let strokePath = CGPath(roundedRect: strokeRect, cornerWidth: cornerRadius - 2, cornerHeight: cornerRadius - 2, transform: nil)
        context.saveGState()
        context.addPath(strokePath)
        context.setLineWidth(4)
        context.replacePathWithStrokedPath()
        context.clip()
        let rimGrad = makeLinearGradient(
            [srgb(0xffffff, alpha: isProd ? 0.34 : 0.22), srgb(0xffffff, alpha: 0.06)],
            locations: [0, 1]
        )
        context.drawLinearGradient(
            rimGrad,
            start: CGPoint(x: tile.midX, y: tile.maxY),
            end: CGPoint(x: tile.midX, y: tile.minY),
            options: []
        )
        context.restoreGState()
    }
}

func renderPNG(size: Int, fullBleed: Bool) -> Data {
    let context = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: rgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    drawMonolithIcon(in: context, size: size, fullBleed: fullBleed)
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

if isIOS {
    let url = URL(fileURLWithPath: outputPath)
    try renderPNG(size: 1024, fullBleed: true).write(to: url)
} else {
    let output = URL(fileURLWithPath: outputPath, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        try renderPNG(size: size, fullBleed: false).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
        try renderPNG(size: size * 2, fullBleed: false).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
    }
}

import AppKit

// Generates the Termiable app icon (macOS .iconset or iOS 1024x1024 PNG).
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

func drawArchitecturalIcon(in context: CGContext, size: Int, fullBleed: Bool) {
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)

    let tile = fullBleed ? CGRect(x: 0, y: 0, width: 1024, height: 1024) : CGRect(x: 88, y: 88, width: 848, height: 848)
    let cornerRadius: CGFloat = fullBleed ? 0 : 192
    let tilePath = fullBleed
        ? CGPath(rect: tile, transform: nil)
        : CGPath(roundedRect: tile, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Soft ambient shadow for macOS Dock tile
    if !fullBleed {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: srgb(0x000000, alpha: 0.36))
        context.setFillColor(isProd ? srgb(0x101013) : srgb(0xf5f4ef))
        context.addPath(tilePath)
        context.fillPath()
        context.restoreGState()
    }

    context.saveGState()
    context.addPath(tilePath)
    context.clip()

    // 1. Base architectural surface (Night Carbon Obsidian for Prod, Day Warm Alabaster for Dev)
    let bgGradient = isProd
        ? makeLinearGradient([srgb(0x1a1a21), srgb(0x121217), srgb(0x0b0b0e)], locations: [0, 0.55, 1])
        : makeLinearGradient([srgb(0xfdfcf8), srgb(0xf5f4ef), srgb(0xeae7de)], locations: [0, 0.55, 1])
    context.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: tile.midX, y: tile.maxY),
        end: CGPoint(x: tile.midX, y: tile.minY),
        options: []
    )

    // 2. Subtle warm solar glow behind the emblem
    let glowCenter = CGPoint(x: tile.midX - tile.width * 0.04, y: tile.midY + tile.height * 0.02)
    let glowColors = isProd
        ? [srgb(0xfa500f, alpha: 0.24), srgb(0xff8204, alpha: 0.09), srgb(0xfa500f, alpha: 0)]
        : [srgb(0xfa500f, alpha: 0.14), srgb(0xff8204, alpha: 0.05), srgb(0xfa500f, alpha: 0)]
    let glow = makeLinearGradient(glowColors, locations: [0, 0.45, 1])
    context.drawRadialGradient(
        glow,
        startCenter: glowCenter,
        startRadius: 0,
        endCenter: glowCenter,
        endRadius: tile.width * 0.54,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 3. Subtle architectural 4x4 grid hairlines + perimeter registration dots (skip center dot behind mark)
    let gridDivisions = 4
    let step = tile.width / CGFloat(gridDivisions)
    context.saveGState()
    context.setStrokeColor(isProd ? srgb(0xffffff, alpha: 0.045) : srgb(0x18181b, alpha: 0.06))
    context.setLineWidth(2)
    for i in 1..<gridDivisions {
        let offset = CGFloat(i) * step
        context.move(to: CGPoint(x: tile.minX + offset, y: tile.minY))
        context.addLine(to: CGPoint(x: tile.minX + offset, y: tile.maxY))
        context.move(to: CGPoint(x: tile.minX, y: tile.minY + offset))
        context.addLine(to: CGPoint(x: tile.maxX, y: tile.minY + offset))
    }
    context.strokePath()

    context.setFillColor(isProd ? srgb(0xffffff, alpha: 0.13) : srgb(0x18181b, alpha: 0.15))
    for ix in 1..<gridDivisions {
        for iy in 1..<gridDivisions {
            if ix == 2 && iy == 2 { continue }
            let dot = CGRect(
                x: tile.minX + CGFloat(ix) * step - 3,
                y: tile.minY + CGFloat(iy) * step - 3,
                width: 6,
                height: 6
            )
            context.fill(dot)
        }
    }
    context.restoreGState()

    // 4. Crisp top solar-orange signature accent strip (matches active selection bar)
    let stripWidth = tile.width * 0.24
    let stripHeight: CGFloat = 10
    let stripRect = CGRect(
        x: tile.midX - stripWidth / 2,
        y: tile.maxY - (fullBleed ? 96 : 74),
        width: stripWidth,
        height: stripHeight
    )
    let stripPath = CGPath(roundedRect: stripRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
    context.saveGState()
    context.addPath(stripPath)
    context.clip()
    let stripGrad = makeLinearGradient([srgb(0xfa500f), srgb(0xff8204), srgb(0xffaf01)], locations: [0, 0.55, 1])
    context.drawLinearGradient(
        stripGrad,
        start: CGPoint(x: stripRect.minX, y: stripRect.midY),
        end: CGPoint(x: stripRect.maxX, y: stripRect.midY),
        options: []
    )
    context.restoreGState()

    // 5. Center Hero Mark: Bold Geometric Terminal Prompt (>) + Block Cursor (_)
    // Scaled cleanly inside the tile so it remains ultra-legible even at 16x16.
    let markScale = fullBleed ? 1.06 : 0.96
    let centerX = tile.midX
    let centerY = tile.midY - (isProd ? 4 : -18)

    context.saveGState()
    context.translateBy(x: centerX, y: centerY)
    context.scaleBy(x: markScale, y: markScale)

    // Geometric chevron '>' polygon (crisp architectural stroke, exact [-158, +158] cap height)
    let chevron = CGMutablePath()
    chevron.move(to: CGPoint(x: -236, y: 158))
    chevron.addLine(to: CGPoint(x: -162, y: 158))
    chevron.addLine(to: CGPoint(x: 4, y: 0))
    chevron.addLine(to: CGPoint(x: -162, y: -158))
    chevron.addLine(to: CGPoint(x: -236, y: -158))
    chevron.addLine(to: CGPoint(x: -70, y: 0))
    chevron.closeSubpath()

    // Soft bevel/glow shadow behind chevron
    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 28,
        color: srgb(0xfa500f, alpha: isProd ? 0.42 : 0.24)
    )
    context.addPath(chevron)
    context.setFillColor(srgb(0xfa500f))
    context.fillPath()
    context.restoreGState()

    // Solar flame gradient fill on chevron
    context.saveGState()
    context.addPath(chevron)
    context.clip()
    let chevronGrad = makeLinearGradient(
        [srgb(0xffaf01), srgb(0xff8204), srgb(0xfa500f)],
        locations: [0, 0.48, 1]
    )
    context.drawLinearGradient(
        chevronGrad,
        start: CGPoint(x: -220, y: 165),
        end: CGPoint(x: 20, y: -165),
        options: []
    )
    context.restoreGState()

    // Warm Alabaster / Carbon Obsidian architectural T monogram matching exact [-158, +158] cap height
    let cursorTopBar = CGRect(x: 34, y: 92, width: 204, height: 66)
    let cursorStem = CGRect(x: 103, y: -158, width: 66, height: 266)
    let cursorPath = CGMutablePath()
    cursorPath.addRoundedRect(in: cursorTopBar, cornerWidth: 8, cornerHeight: 8)
    cursorPath.addRoundedRect(in: cursorStem, cornerWidth: 8, cornerHeight: 8)

    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -8),
        blur: 22,
        color: srgb(0x000000, alpha: isProd ? 0.35 : 0.14)
    )
    context.addPath(cursorPath)
    context.setFillColor(isProd ? srgb(0xfafaf4) : srgb(0x18181b))
    context.fillPath()
    context.restoreGState()

    // Crisp subtle top specular sheen on the T-cursor
    context.saveGState()
    context.addPath(cursorPath)
    context.clip()
    let cursorGrad = isProd
        ? makeLinearGradient([srgb(0xffffff), srgb(0xf4f3ec)], locations: [0, 1])
        : makeLinearGradient([srgb(0x27272d), srgb(0x141418)], locations: [0, 1])
    context.drawLinearGradient(
        cursorGrad,
        start: CGPoint(x: 136, y: 158),
        end: CGPoint(x: 136, y: -158),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    context.restoreGState()

    context.restoreGState()

    // 6. Clean "DEV" architectural pill badge at bottom of Dev icon
    if !isProd {
        let badgeW: CGFloat = 176
        let badgeH: CGFloat = 54
        let badgeRect = CGRect(x: tile.midX - badgeW / 2, y: tile.minY + (fullBleed ? 76 : 58), width: badgeW, height: badgeH)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 14, cornerHeight: 14, transform: nil)
        context.saveGState()
        context.addPath(badgePath)
        context.setFillColor(srgb(0x18181b))
        context.fillPath()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 30, weight: .bold),
            .foregroundColor: NSColor(cgColor: srgb(0xfafaf4))!,
            .kern: 4.5,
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

    // 7. Crisp outer architectural rim highlight on macOS tile
    if !fullBleed {
        let strokeRect = tile.insetBy(dx: 2, dy: 2)
        let strokePath = CGPath(roundedRect: strokeRect, cornerWidth: cornerRadius - 2, cornerHeight: cornerRadius - 2, transform: nil)
        context.addPath(strokePath)
        context.setStrokeColor(isProd ? srgb(0xffffff, alpha: 0.14) : srgb(0x18181b, alpha: 0.14))
        context.setLineWidth(4)
        context.strokePath()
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
    drawArchitecturalIcon(in: context, size: size, fullBleed: fullBleed)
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

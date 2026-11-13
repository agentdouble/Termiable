import AppKit

// Compiled together with Sources/Termia/SunArt.swift by build-app.sh:
// the icon is the app's own print, a cream sun with a quiet face on brown paper.
let arguments = CommandLine.arguments
let isProd = arguments[1] == "prod"
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Stable prints the cream sun on brown; Dev swaps them, a brown sun on cream.
let ground: UInt32 = isProd ? SunArt.brown : 0xe6dccb
let sun: UInt32 = isProd ? SunArt.cream : SunArt.brown
let grain = SunArt.grainTile(over: ground, amount: 0.03, maxAlpha: 0.14)!

func icon(size: Int) -> Data {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: size * 4, space: rgb,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    let tile = CGRect(x: 88, y: 88, width: 848, height: 848)
    let shape = CGPath(roundedRect: tile, cornerWidth: 192, cornerHeight: 192, transform: nil)
    context.saveGState()
    context.addPath(shape)
    context.clip()
    context.setFillColor(SunArt.color(ground))
    context.fill(tile)
    SunArt.drawSun(context, center: CGPoint(x: tile.midX, y: tile.midY), radius: 272,
                   sun: SunArt.color(sun), face: SunArt.color(ground))
    // The grain covers sun and paper alike; below 128 pixels it would only blur the edges.
    if size >= 128 {
        context.interpolationQuality = .high
        context.draw(grain, in: CGRect(x: 0, y: 0, width: 512, height: 512), byTiling: true)
    }
    context.restoreGState()
    context.addPath(shape)
    context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: isProd ? 0.14 : 0.4))
    context.setLineWidth(4)
    context.strokePath()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size: size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size: size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

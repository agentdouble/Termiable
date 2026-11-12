import AppKit

// Compiled together with Sources/Termia/NocturnePainting.swift by build-app.sh:
// the icon is the same night scene as the app, painted with a bolder brush.
let arguments = CommandLine.arguments
let isProd = arguments[1] == "prod"
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Stable keeps the ultramarine night; Dev paints the same scene at dusk.
let palette = isProd ? NocturnePainting.Palette.night
    : NocturnePainting.Palette(sky: 0xe8843a, deepSky: 0x6e2412, stroke: 0xffefd0, ink: 0x1c0a07,
                               glow: 0xfff3d2, moon: 0xfff6e6)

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
    context.translateBy(x: tile.minX, y: tile.minY)
    NocturnePainting(palette: palette, composition: .icon).draw(in: context, size: tile.size)
    context.restoreGState()
    context.addPath(shape)
    context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12))
    context.setLineWidth(4)
    context.strokePath()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size: size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size: size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

import AppKit

// Compiled together with Sources/Termia/HalftoneArt.swift by build-app.sh:
// the icon is the app's own halftone sky, printed with coarser cells for the Dock.
let arguments = CommandLine.arguments
let isProd = arguments[1] == "prod"
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Stable prints the night sky in navy ink and cream; Dev prints the same sky in sepia.
let palette = isProd
    ? HalftoneArt.Palette(ramp: HalftoneArt.Palette.ink, sky: 0.03, shade: 0.45, light: 1, sparkle: 0x6c878b,
                          sparkleRate: 0.03, skyContrast: 1)
    : HalftoneArt.Palette(ramp: [0x1c0d06, 0x4a2412, 0x8a4a24, 0xc98a4c, 0xecc589, 0xfbf0d2], sky: 0.03,
                          shade: 0.45, light: 1, sparkle: 0xc98a4c, sparkleRate: 0.03, skyContrast: 1)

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
    // 22 cells of 40 units overflow the tile a little on every side; the clip trims them.
    let cells = 22, cellSize: CGFloat = 40
    let overflow = (CGFloat(cells) * cellSize - tile.width) / 2
    context.translateBy(x: tile.minX - overflow, y: tile.minY - overflow)
    context.setShouldAntialias(false)
    HalftoneArt.draw(context, columns: cells, rows: cells, cellSize: cellSize, palette: palette, seed: 0x1c0,
                     field: HalftoneArt.scene(columns: cells, rows: cells, palette: palette, seed: 0x1c0))
    context.restoreGState()
    context.addPath(shape)
    context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16))
    context.setLineWidth(4)
    context.strokePath()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size: size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size: size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

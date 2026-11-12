import AppKit

// Compiled together with Sources/Termia/CumulusArt.swift by build-app.sh:
// the icon is the app's own sky, with clouds rising from the bottom right.
let arguments = CommandLine.arguments
let isProd = arguments[1] == "prod"
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Stable keeps the azure afternoon; Dev shows the same sky at golden hour.
let palette = isProd ? CumulusArt.Palette.day
    : CumulusArt.Palette(skyDeep: 0xd9653a, skyMid: 0xee9752, skyPale: 0xffd6a0, haze: 0xfff4e0, hazeAlpha: 0.65,
                         cloudLight: 0xfff6ea, cloudShade: 0xdcae90, cloudCore: 0xbd896c)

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
    // Coarser grain than the interface, so the film texture survives in the Dock.
    CumulusArt.drawScene(context, size: tile.size, palette: palette,
                         grain: size >= 256 ? CumulusArt.grainTile(pixels: 512, intensity: 0.05) : nil,
                         cloudHeight: 0.5, cloudWidth: 0.95)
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

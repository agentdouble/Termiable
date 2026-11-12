import AppKit

// Compiled together with Sources/Termia/CumulusArt.swift by build-app.sh:
// the icon is the app's own scene, a cloud floating over the meadow.
let arguments = CommandLine.arguments
let isProd = arguments[1] == "prod"
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Stable keeps the periwinkle afternoon; Dev shows the same meadow at sunset.
var palette = CumulusArt.Palette.day
if !isProd {
    palette.skyTop = 0xe0703a
    palette.skyHorizon = 0xf5b26b
    palette.cloudLight = 0xfff1dc
    palette.cloudShade = 0xd9a77d
}
let scene = CumulusArt.Scene(palette: palette, showsMeteor: true, horizon: 0.3, cloudWidth: 0.66, cloudCenterY: 0.56)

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
    // Coarser grain than the interface, so the paper texture survives in the Dock.
    CumulusArt.draw(scene, in: context, size: tile.size,
                    grain: size >= 256 ? CumulusArt.grainTile(pixels: 512, intensity: 0.09) : nil)
    context.restoreGState()
    context.addPath(shape)
    context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
    context.setLineWidth(4)
    context.strokePath()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size: size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size: size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

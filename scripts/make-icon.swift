import AppKit

let arguments = CommandLine.arguments
let isProd = arguments[1] == "prod"
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func icon(size: Int) -> Data {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: size * 4, space: rgb,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    let tile = CGPath(roundedRect: CGRect(x: 88, y: 88, width: 848, height: 848),
                      cornerWidth: 192, cornerHeight: 192, transform: nil)
    context.saveGState()
    context.addPath(tile)
    context.clip()
    let top = color(isProd ? 0x399dff : 0xf78b36)
    let bottom = color(isProd ? 0x173da7 : 0x9c3920)
    let gradient = CGGradient(colorsSpace: rgb, colors: [top, bottom] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 250, y: 960),
                               end: CGPoint(x: 750, y: 90), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()

    let panel = CGPath(roundedRect: CGRect(x: 193, y: 271, width: 638, height: 482),
                       cornerWidth: 112, cornerHeight: 112, transform: nil)
    context.addPath(panel)
    context.setFillColor(color(isProd ? 0x102650 : 0x351b22))
    context.fillPath()
    context.setStrokeColor(color(0xffffff))
    context.setLineWidth(55)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 324, y: 601))
    context.addLine(to: CGPoint(x: 439, y: 507))
    context.addLine(to: CGPoint(x: 324, y: 413))
    context.move(to: CGPoint(x: 528, y: 413))
    context.addLine(to: CGPoint(x: 694, y: 413))
    context.strokePath()
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size: size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size: size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

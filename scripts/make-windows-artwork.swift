import AppKit

@main
struct Artwork {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, palette) in [("Day", HalftoneArt.Palette.day), ("Night", .night)] {
            try write(HalftoneArt.skyTile(cells: 64, palette: palette), to: directory, name: "Sky" + name)
            let bank = HalftoneArt.cloudBank(columns: 240, rows: 60, palette: palette, seed: 0xc10d_ba4c)
            try write(HalftoneArt.image(columns: 240, rows: 60, palette: palette, seed: 0xc10d_ba4c, field: bank),
                      to: directory, name: "Bank" + name)
            let wisp = HalftoneArt.cloudWisp(columns: 160, rows: 30, palette: palette, seed: 0x3157_a1e)
            try write(HalftoneArt.image(columns: 160, rows: 30, palette: palette, seed: 0x3157_a1e, field: wisp),
                      to: directory, name: "Wisp" + name)
        }
    }

    static func write(_ image: CGImage?, to directory: URL, name: String) throws {
        guard let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: directory.appendingPathComponent(name + ".png"))
    }
}

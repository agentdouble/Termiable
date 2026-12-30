import AppKit
import AppUI
import ImageIO

/// Small versions of the images attached to a conversation. A full-size screenshot takes tens of megabytes
/// once decoded, whatever the size it is shown at, and decoding it holds the main thread.
enum ChatThumbnail {
    private struct Decoded: @unchecked Sendable { let image: CGImage }

    private static let queue = DispatchQueue(label: "com.agentdouble.termia.thumbnails", qos: .userInitiated)
    private nonisolated(unsafe) static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()

    /// Fills `view` at once when the image is known, a moment later otherwise. `symbolSize` is for a missing file.
    @MainActor static func load(_ path: String, size: NSSize, symbolSize: CGFloat, into view: NSImageView) {
        view.imageScaling = .scaleProportionallyUpOrDown
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return showSymbol(symbolSize, in: view)
        }
        // A screenshot is often taken again at the same path.
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let key = "\(path)|\(date)|\(attributes[.size] ?? 0)|\(size)"
        if let known = cache.object(forKey: key as NSString) {
            view.image = known
            return
        }
        let pixels = max(size.width, size.height) * 2
        queue.async { [weak view] in
            let decoded = downsampled(path, pixels: pixels).map(Decoded.init)
            DispatchQueue.main.async { [weak view] in
                // ImageIO does not read every format AppKit does.
                guard let image = decoded.map({ NSImage(cgImage: $0.image, size: .zero) }) ?? NSImage(contentsOfFile: path) else {
                    if let view { showSymbol(symbolSize, in: view) }
                    return
                }
                cache.setObject(image, forKey: key as NSString)
                view?.image = image
            }
        }
    }

    static func downsampled(_ path: String, pixels: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    @MainActor private static func showSymbol(_ size: CGFloat, in view: NSImageView) {
        view.image = WorkspaceTheme.symbol("photo", size: size, weight: .regular, color: WorkspaceTheme.muted)
        view.imageScaling = .scaleProportionallyDown
    }
}

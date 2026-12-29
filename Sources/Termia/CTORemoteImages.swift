import ChatableModule
import Foundation
import ImageIO
import MimpliControlCore

/// Checks the image files named by a remote CTO message before they are copied into the conversation.
enum CTORemoteImages {
    static let maximumCount = 10
    static let maximumBytes = 20_000_000

    static func validatedURLs(_ paths: [String]) throws -> [URL] {
        guard paths.count <= maximumCount else {
            throw ControlFailure("Un message CTO accepte au plus \(maximumCount) images.")
        }
        return try paths.map { path in
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let name = url.lastPathComponent
            guard path.hasPrefix("/") else {
                throw ControlFailure("Le chemin de l’image doit être absolu : \(name)")
            }
            guard ChatableImageAttachment.supportedExtensions.contains(url.pathExtension.lowercased()) else {
                throw ControlFailure("Format d’image non pris en charge : \(name)")
            }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize else {
                throw ControlFailure("Image introuvable : \(name)")
            }
            guard size <= maximumBytes else {
                throw ControlFailure("Image trop volumineuse : \(name)")
            }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
                throw ControlFailure("Image illisible : \(name)")
            }
            return url
        }
    }
}

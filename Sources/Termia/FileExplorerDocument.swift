import Foundation

struct FileExplorerState: Codable, Equatable {
    var id = UUID()
    var isOpen = true
    var paths: [String] = []
    var selectedPath: String?
    var expandedPaths: [String] = []
}

/// Keeps bytes/encoding separate from the text view so opening a file cannot alter it.
final class ExplorerDocument {
    let id = UUID()
    let undoManager = UndoManager()
    var path: String
    var preview: Bool
    private(set) var original: Data
    let encoding: String.Encoding?
    let hasUTF8BOM: Bool
    private let preamble: Data
    var text: String? { didSet { cachedDirty = nil } }
    var selection = NSRange(location: 0, length: 0)
    var scrollY: CGFloat = 0
    private var cachedDirty: Bool?
    var dirty: Bool {
        if let cachedDirty { return cachedDirty }
        let dirty = encoded != original
        cachedDirty = dirty
        return dirty
    }
    var encoded: Data {
        guard let text, let encoding, let data = text.data(using: encoding) else { return original }
        return preamble + data
    }

    init(path: String, file: ExplorerFile, preview: Bool) {
        self.path = path; original = file.data; self.preview = preview
        hasUTF8BOM = file.data.starts(with: [0xef, 0xbb, 0xbf])
        if ["pdf", "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp", "ico"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) {
            preamble = Data(); encoding = nil; text = nil
            return
        }
        if file.data.starts(with: [0xff, 0xfe]) {
            preamble = Data([0xff, 0xfe]); encoding = .utf16LittleEndian
            text = String(data: file.data.dropFirst(2), encoding: .utf16LittleEndian)
        } else if file.data.starts(with: [0xfe, 0xff]) {
            preamble = Data([0xfe, 0xff]); encoding = .utf16BigEndian
            text = String(data: file.data.dropFirst(2), encoding: .utf16BigEndian)
        } else {
            preamble = hasUTF8BOM ? Data([0xef, 0xbb, 0xbf]) : Data()
            let data = hasUTF8BOM ? file.data.dropFirst(3) : file.data
            if !data.contains(0), let value = String(data: data, encoding: .utf8) {
                encoding = .utf8; text = value
            } else { encoding = nil; text = nil }
        }
    }

    func markSaved(_ data: Data) { original = data; cachedDirty = nil }
}

/// Unsaved buffers live in private per-session recovery files, never in workspace.json.
struct ExplorerRecovery {
    let directory: URL
    struct Draft: Codable { let path: String; let original: Data; let edited: Data }
    init(session: UUID, root: URL? = nil) {
        let support = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.agentdouble.termia")
        directory = support.appendingPathComponent("ExplorerRecovery").appendingPathComponent(session.uuidString)
    }
    private func url(_ path: String) -> URL { directory.appendingPathComponent(ExplorerFile.fingerprint(Data(path.utf8)) + ".json") }
    func save(_ document: ExplorerDocument) throws {
        if !document.dirty { try remove(document.path); return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Draft(path: document.path, original: document.original, edited: document.encoded))
            .write(to: url(document.path), options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url(document.path).path)
    }
    func load(_ path: String) throws -> Draft? {
        guard FileManager.default.fileExists(atPath: url(path).path) else { return nil }
        return try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url(path)))
    }
    func remove(_ path: String) throws {
        if FileManager.default.fileExists(atPath: url(path).path) { try FileManager.default.removeItem(at: url(path)) }
    }
}

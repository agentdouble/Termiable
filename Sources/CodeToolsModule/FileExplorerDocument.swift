import AppUI
import RemoteSSH
import Foundation

public struct FileExplorerState: Codable, Equatable, Sendable {
    public var id: UUID
    public var isOpen: Bool
    public var paths: [String]
    public var selectedPath: String?
    public var expandedPaths: [String]

    public init(
        id: UUID = UUID(),
        isOpen: Bool = true,
        paths: [String] = [],
        selectedPath: String? = nil,
        expandedPaths: [String] = []
    ) {
        self.id = id
        self.isOpen = isOpen
        self.paths = paths
        self.selectedPath = selectedPath
        self.expandedPaths = expandedPaths
    }
}

/// Keeps bytes/encoding separate from the text view so opening a file cannot alter it.
public final class ExplorerDocument {
    public let id = UUID()
    public let undoManager = UndoManager()
    public var path: String
    public var preview: Bool
    public private(set) var original: Data
    public let encoding: String.Encoding?
    public let hasUTF8BOM: Bool
    private let preamble: Data
    public var text: String? { didSet { cachedDirty = nil } }
    public var selection = NSRange(location: 0, length: 0)
    public var scrollY: CGFloat = 0
    private var cachedDirty: Bool?
    public var dirty: Bool {
        if let cachedDirty { return cachedDirty }
        let dirty = encoded != original
        cachedDirty = dirty
        return dirty
    }
    public var encoded: Data {
        guard let text, let encoding, let data = text.data(using: encoding) else { return original }
        return preamble + data
    }

    public init(path: String, file: ExplorerFile, preview: Bool) {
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

    public func markSaved(_ data: Data) { original = data; cachedDirty = nil }
}

/// Unsaved buffers live in private per-session recovery files, never in workspace.json.
public struct ExplorerRecovery {
    public let directory: URL
    public struct Draft: Codable { let path: String; let original: Data; let edited: Data }
    public init(session: UUID, root: URL? = nil) {
        let support = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.agentdouble.termia")
        directory = support.appendingPathComponent("ExplorerRecovery").appendingPathComponent(session.uuidString)
    }
    private func url(_ path: String) -> URL { directory.appendingPathComponent(ExplorerFile.fingerprint(Data(path.utf8)) + ".json") }
    public func save(_ document: ExplorerDocument) throws {
        if !document.dirty { try remove(document.path); return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Draft(path: document.path, original: document.original, edited: document.encoded))
            .write(to: url(document.path), options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url(document.path).path)
    }
    public func load(_ path: String) throws -> Draft? {
        guard FileManager.default.fileExists(atPath: url(path).path) else { return nil }
        return try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url(path)))
    }
    public func remove(_ path: String) throws {
        if FileManager.default.fileExists(atPath: url(path).path) { try FileManager.default.removeItem(at: url(path)) }
    }
}

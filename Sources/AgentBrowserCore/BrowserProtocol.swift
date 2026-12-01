import Foundation

public struct BrowserAccess: Codable, Sendable {
    public let session: String
    public let token: String
    public let label: String
    public let socket: String

    public init(session: String, token: String = UUID().uuidString, label: String, socket: String) {
        self.session = session; self.token = token; self.label = label; self.socket = socket
    }

    public static func read(_ path: String) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    public func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public struct BrowserFailure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

enum BrowserJSON {
    static func encode(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) }
    static func string(_ value: Any) throws -> String { String(decoding: try encode(value), as: UTF8.self) }
    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrowserFailure("Invalid browser message.")
        }
        return object
    }
}

final class BrowserResourceCache {
    private let lock = NSLock()
    private let directoryProvider: () -> URL?
    private let reader: (URL) throws -> String
    private var cachedScripts: [String: String] = [:]
    private var loadCounts: [String: Int] = [:]

    init(
        directoryProvider: @escaping () -> URL? = { Bundle.module.url(forResource: "Resources", withExtension: nil) },
        reader: @escaping (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }
    ) {
        self.directoryProvider = directoryProvider
        self.reader = reader
    }

    var extensionDirectory: URL {
        let base = directoryProvider() ?? Bundle.module.bundleURL.appendingPathComponent("Resources")
        return base.appendingPathComponent("ChromeExtension")
    }

    func script(named filename: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedScripts[filename] {
            return cached
        }
        let value: String
        if let directory = directoryProvider() {
            loadCounts[filename, default: 0] += 1
            value = (try? reader(directory.appendingPathComponent(filename))) ?? ""
        } else {
            value = ""
        }
        cachedScripts[filename] = value
        return value
    }

    func loadCount(for filename: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return loadCounts[filename, default: 0]
    }
}

public enum BrowserResources {
    static let cache = BrowserResourceCache()

    public static var extensionDirectory: URL { cache.extensionDirectory }
    public static var pageScript: String { cache.script(named: "page.js") }
    static var cursorScript: String { cache.script(named: "cursor.js") }
    static var popupScript: String { cache.script(named: "popups.js") }
}

import Foundation

public struct ControlFailure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum ControlJSON {
    public static func encode(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
    public static func string(_ value: Any) throws -> String { String(decoding: try encode(value), as: UTF8.self) }
    public static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ControlFailure("Expected a JSON object.")
        }
        return value
    }
}

public struct ControlAccess: Codable, Sendable {
    public let socket: String
    public let token: String
    public init(socket: String, token: String = UUID().uuidString) { self.socket = socket; self.token = token }
    public static func read(_ path: String) throws -> Self {
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
        catch { throw ControlFailure("Mimpli control is unavailable. Open the selected Mimpli app first.") }
    }
    public func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func configuration(dev: Bool) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(dev ? "com.agentdouble.termish.dev" : "com.agentdouble.termia")
            .appendingPathComponent("Control/access.json")
    }
}

public enum ControlAgentLaunch {
    public static func codexArguments(helper: String, configuration: String, original: [String]) throws -> [String] {
        ["-c", "mcp_servers.mimpli.command=\(try ControlJSON.string(helper))",
         "-c", "mcp_servers.mimpli.args=\(try ControlJSON.string(["--config", configuration, "mcp"]))",
         "-c", "mcp_servers.mimpli.enabled=true"] + original
    }
}

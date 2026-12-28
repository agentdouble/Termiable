import AppUI
import Foundation

/// Loads bundled/repository Python RPC helpers from `RemoteSession/rpc/` and caches them in memory.
public enum RemotePythonScripts {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]

    public static func directoryURL() -> URL {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("RemoteSession/rpc", isDirectory: true),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("fs.py").path) {
            return bundled
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repoRoot.appendingPathComponent("scripts/remote-session/rpc", isDirectory: true)
    }

    public static func source(named filename: String) -> String {
        lock.lock()
        if let cached = cache[filename] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let url = directoryURL().appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else {
            preconditionFailure("Missing bundled remote RPC script: \(filename) at \(url.path)")
        }

        lock.lock()
        cache[filename] = content
        lock.unlock()
        return content
    }
}

public extension RemoteExecution {
    static func runPythonScript(
        _ connection: SSHConnection,
        named filename: String,
        arguments: [String] = [],
        timeout: TimeInterval = 25,
        input: Data? = nil
    ) throws -> Data {
        if isWindows(connection) {
            throw RemoteFailure(WindowsRemoteShell.unsupportedFeatureMessage(for: "L’exécution du script distant \(filename)"))
        }
        let script = RemotePythonScripts.source(named: filename)
        return try run(
            connection,
            command: ShellQuote.command(["python3", "-c", script] + arguments),
            timeout: timeout,
            input: input
        )
    }
}

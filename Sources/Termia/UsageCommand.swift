import Darwin
import Foundation

/// Small, bounded, background-only commands. No shells or credentials in arguments.
enum UsageCommand {
    static func run(_ executable: URL, arguments: [String], input: Data? = nil,
                    responseID: Int? = nil, timeout: TimeInterval = 15) throws -> Data {
        let expiration = CommandExpiration()
        let process = Process()
        let output = Pipe()
        let stdin = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin
        try process.run()
        let deadline = DispatchWorkItem {
            guard process.isRunning else { return }
            expiration.markExpired()
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer {
            deadline.cancel()
            try? stdin.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            try? output.fileHandleForReading.close()
        }
        if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
        var bytes = Data()
        var pending = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            bytes.append(chunk)
            guard bytes.count <= 1_048_576 else { throw AgentUsageError.unavailable }
            if let responseID {
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       object["id"] as? Int == responseID { return line }
                }
            }
        }
        process.waitUntilExit()
        if expiration.hasExpired { throw AgentUsageError.timedOut }
        guard process.terminationStatus == 0 else { throw AgentUsageError.commandFailed(process.terminationStatus) }
        guard responseID == nil else { throw AgentUsageError.unavailable }
        return bytes
    }

    static func executable(named name: String,
                           environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           bundledCommands: URL? = Bundle.main.resourceURL?.appendingPathComponent("AgentCommands")) -> URL? {
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        let wrapper = bundledCommands?.resolvingSymlinksInPath().standardizedFileURL.path
        return paths.lazy.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }.first { candidate in
            // Finder supplies a minimal PATH. Mimpli prepends its interactive
            // wrappers, which cannot find the real CLI from that PATH themselves.
            // Usage queries must call the real installation directly, including
            // when a PATH alias points back into the app's wrapper directory.
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.deletingLastPathComponent().path != wrapper else { return false }
            var directory = ObjCBool(false)
            return FileManager.default.fileExists(atPath: resolved.path, isDirectory: &directory)
                && !directory.boolValue && FileManager.default.isExecutableFile(atPath: resolved.path)
        }
    }
}

private final class CommandExpiration: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false
    func markExpired() { lock.lock(); expired = true; lock.unlock() }
    var hasExpired: Bool { lock.lock(); defer { lock.unlock() }; return expired }
}

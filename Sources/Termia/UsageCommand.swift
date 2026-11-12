import Darwin
import Foundation

/// Small, bounded, background-only commands. No shells or credentials in arguments.
enum UsageCommand {
    static func run(_ executable: URL, arguments: [String], input: Data? = nil,
                    responseID: Int? = nil, timeout: TimeInterval = 15) throws -> Data {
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
        guard process.terminationStatus == 0, responseID == nil else { throw AgentUsageError.timedOut }
        return bytes
    }

    static func executable(named name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return paths.lazy.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

import Darwin
import Foundation

/// Small, bounded, background-only commands. No shells or credentials in arguments.
enum UsageCommand {
    static func run(_ executable: URL, arguments: [String], input: Data? = nil,
                    responseID: Int? = nil, timeout: TimeInterval = 15,
                    environment: [String: String]? = nil,
                    currentDirectory: URL? = nil,
                    stopOnStderrMatch: (@Sendable (String) -> Error?)? = nil) throws -> Data {
        let guardState = CommandGuard()
        let process = Process()
        let output = Pipe()
        let stdin = input == nil ? nil : Pipe()
        let stderrPipe = stopOnStderrMatch == nil ? nil : Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        if let environment { process.environment = environment }
        process.standardOutput = output
        process.standardError = stderrPipe ?? FileHandle.nullDevice
        process.standardInput = stdin ?? FileHandle.nullDevice
        try process.run()
        let terminateProcess: @Sendable () -> Void = {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        let deadline = DispatchWorkItem {
            guard process.isRunning else { return }
            guardState.markExpired()
            terminateProcess()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        let stderrGroup = DispatchGroup()
        if let stderrPipe, let stopOnStderrMatch {
            stderrGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { stderrGroup.leave() }
                var text = ""
                let reader = stderrPipe.fileHandleForReading
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    if text.utf8.count < 16_384 {
                        text.append(String(decoding: chunk, as: UTF8.self))
                        if let error = stopOnStderrMatch(text), guardState.recordEarlyError(error) {
                            terminateProcess()
                        }
                    }
                }
            }
        }
        defer {
            deadline.cancel()
            try? stdin?.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            try? output.fileHandleForReading.close()
            try? stderrPipe?.fileHandleForReading.close()
        }
        if let input, let stdin { try stdin.fileHandleForWriting.write(contentsOf: input) }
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
        if stderrPipe != nil { _ = stderrGroup.wait(timeout: .now() + 0.5) }
        if let error = guardState.earlyError { throw error }
        if guardState.hasExpired { throw AgentUsageError.timedOut }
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

private final class CommandGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false
    private var capturedError: Error?

    func markExpired() {
        lock.lock()
        expired = true
        lock.unlock()
    }

    var hasExpired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }

    func recordEarlyError(_ error: Error) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard capturedError == nil else { return false }
        capturedError = error
        return true
    }

    var earlyError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return capturedError
    }
}

import Darwin
import Foundation
import TerminalSession

struct AgyChatTurnRequest: Sendable {
    let prompt: String
    let conversationID: String?
    let workingDirectory: URL
    let additionalDirectories: [String]
}

struct AgyChatTurnResult: Equatable, Sendable {
    let conversationID: String?
    let responseText: String
}

enum AgyChatStreamUpdate: Equatable, Sendable {
    case conversationID(String)
    case textDelta(String)
    case activity(String?)
}

enum AgyChatTurnOutcome: Equatable, Sendable {
    case success(AgyChatTurnResult)
    case failure(String)
    case cancelled
}

protocol ChatAgentTurnHandle: AnyObject {
    func cancel()
}

protocol ChatAgentRunning: AnyObject {
    func runTurn(
        _ request: AgyChatTurnRequest,
        onUpdate: @escaping @Sendable (AgyChatStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (AgyChatTurnOutcome) -> Void
    ) -> ChatAgentTurnHandle
}

/// Pure NDJSON parser for `agy --output-format stream-json` output lines.
enum AgyStreamEvent: Equatable, Sendable {
    case initialized(conversationID: String?)
    case textDelta(String, conversationID: String?)
    case toolActivity(String?, conversationID: String?)
    case result(conversationID: String?, status: String, response: String?, error: String?)

    static func parse(line data: Data) -> AgyStreamEvent? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = json["event"] as? String else {
            return nil
        }

        switch event {
        case "init":
            let cid = (json["conversation_id"] as? String)
                ?? ((json["init"] as? [String: Any])?["conversation_id"] as? String)
            return .initialized(conversationID: KanbanTicket.cleanedOptional(cid))

        case "step_update":
            guard let update = json["step_update"] as? [String: Any] else { return nil }
            let cid = KanbanTicket.cleanedOptional(update["conversation_id"] as? String)
            let stepType = (update["step_type"] as? String ?? "").lowercased()
            let state = (update["state"] as? String ?? "").uppercased()

            if stepType == "agent_response" {
                if let delta = update["text_delta"] as? String, !delta.isEmpty {
                    return .textDelta(delta, conversationID: cid)
                }
                return nil
            }
            if stepType == "tool" {
                if state == "ACTIVE" {
                    let toolName = (update["tool_name"] as? String)
                        ?? ((update["tool_info"] as? [String: Any])?["name"] as? String)
                        ?? "outil"
                    let params = (update["tool_info"] as? [String: Any])?["parameters"] as? [String: Any]
                    return .toolActivity(describeTool(name: toolName, parameters: params), conversationID: cid)
                } else if state == "DONE" {
                    return .toolActivity(nil, conversationID: cid)
                }
            }
            return nil

        case "result":
            guard let result = json["result"] as? [String: Any] else { return nil }
            let cid = KanbanTicket.cleanedOptional(
                (result["conversation_id"] as? String) ?? (json["conversation_id"] as? String)
            )
            let status = (result["status"] as? String ?? "SUCCESS").uppercased()
            let response = result["response"] as? String
            let error = KanbanTicket.cleanedOptional(
                (result["error"] as? String) ?? (result["message"] as? String)
            )
            return .result(conversationID: cid, status: status, response: response, error: error)

        default:
            return nil
        }
    }

    static func describeTool(name: String, parameters: [String: Any]?) -> String {
        let lower = name.lowercased()
        let pathParam = (parameters?["Path"] as? String)
            ?? (parameters?["path"] as? String)
            ?? (parameters?["AbsolutePath"] as? String)
            ?? (parameters?["DirectoryPath"] as? String)
            ?? (parameters?["SearchPath"] as? String)
        let basename = pathParam.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }

        switch lower {
        case "read_file", "view_file":
            return basename.map { "Lecture de \($0)…" } ?? "Lecture d’un fichier…"
        case "grep_search":
            if let query = (parameters?["Query"] as? String) ?? (parameters?["query"] as? String), !query.isEmpty {
                let short = query.count > 28 ? String(query.prefix(28)) + "…" : query
                return "Recherche « \(short) »…"
            }
            return "Recherche dans le code…"
        case "find_by_name", "list_dir":
            return basename.map { "Exploration de \($0)…" } ?? "Exploration des fichiers…"
        case "run_command":
            return "Exécution d’une commande…"
        case "search_web", "read_url_content":
            return "Recherche en ligne…"
        default:
            return "Action : \(name)…"
        }
    }
}

/// Runs `agy --output-format stream-json` in the background and streams incremental updates.
final class AgyChatClient: ChatAgentRunning {
    private let resolveExecutable: @Sendable () -> URL?
    private let baseEnvironment: @Sendable () -> [String: String]

    init(
        resolveExecutable: @escaping @Sendable () -> URL? = { UsageCommand.executable(named: "agy") },
        baseEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    ) {
        self.resolveExecutable = resolveExecutable
        self.baseEnvironment = baseEnvironment
    }

    static func buildArguments(for request: AgyChatTurnRequest) -> [String] {
        var args = ["--output-format", "stream-json", "--disable-slash-commands"]
        if let cid = KanbanTicket.cleanedOptional(request.conversationID) {
            args += ["--conversation", cid]
        }
        var seenDirs = Set<String>()
        seenDirs.insert(KanbanTicket.standardizedPath(request.workingDirectory.path))
        for dir in request.additionalDirectories {
            let norm = KanbanTicket.standardizedPath(dir)
            guard !norm.isEmpty, seenDirs.insert(norm).inserted else { continue }
            args += ["--add-dir", norm]
        }
        args += ["-p", request.prompt]
        return args
    }

    static func enrichedEnvironment(
        from base: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: String] {
        var env = base
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let requiredPaths = [
            home.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        var existing = (env["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        for path in requiredPaths where !existing.contains(path) {
            existing.append(path)
        }
        env["PATH"] = existing.joined(separator: ":")
        return env
    }

    func runTurn(
        _ request: AgyChatTurnRequest,
        onUpdate: @escaping @Sendable (AgyChatStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (AgyChatTurnOutcome) -> Void
    ) -> ChatAgentTurnHandle {
        let handle = ProcessTurnHandle()
        let executableResolver = resolveExecutable
        let envProvider = baseEnvironment

        DispatchQueue.global(qos: .userInitiated).async {
            guard let executable = executableResolver() else {
                onComplete(.failure("La commande `agy` est introuvable sur ce Mac."))
                return
            }

            let process = Process()
            process.executableURL = executable
            process.arguments = Self.buildArguments(for: request)
            process.currentDirectoryURL = request.workingDirectory
            process.environment = Self.enrichedEnvironment(from: envProvider())
            process.standardInput = FileHandle.nullDevice

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            guard handle.attach(process: process) else {
                onComplete(.cancelled)
                return
            }

            do {
                try process.run()
            } catch {
                handle.markFinished()
                onComplete(.failure("Impossible de lancer `agy` : \(error.localizedDescription)"))
                return
            }

            let stderrCollector = StderrCollector()
            let stderrGroup = DispatchGroup()
            stderrGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { stderrGroup.leave() }
                let reader = stderrPipe.fileHandleForReading
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    stderrCollector.append(chunk)
                }
            }

            var capturedConversationID = request.conversationID
            var accumulatedText = ""
            var finalResultStatus: String?
            var finalResultResponse: String?
            var finalResultError: String?

            func handleLine(_ lineData: Data) {
                guard let parsed = AgyStreamEvent.parse(line: lineData) else { return }
                switch parsed {
                case .initialized(let cid):
                    if let cid {
                        capturedConversationID = cid
                        onUpdate(.conversationID(cid))
                    }
                case .textDelta(let delta, let cid):
                    if let cid, capturedConversationID != cid {
                        capturedConversationID = cid
                        onUpdate(.conversationID(cid))
                    }
                    accumulatedText.append(delta)
                    onUpdate(.activity(nil))
                    onUpdate(.textDelta(delta))
                case .toolActivity(let label, let cid):
                    if let cid, capturedConversationID != cid {
                        capturedConversationID = cid
                        onUpdate(.conversationID(cid))
                    }
                    onUpdate(.activity(label))
                case .result(let cid, let status, let response, let error):
                    if let cid {
                        capturedConversationID = cid
                        onUpdate(.conversationID(cid))
                    }
                    finalResultStatus = status
                    finalResultResponse = response
                    finalResultError = error
                }
            }

            var pending = Data()
            let stdoutReader = stdoutPipe.fileHandleForReading
            while true {
                let chunk = stdoutReader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0a) {
                    let lineData = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    handleLine(lineData)
                }
            }
            if !pending.isEmpty {
                handleLine(pending)
            }

            process.waitUntilExit()
            handle.markFinished()
            _ = stderrGroup.wait(timeout: .now() + 1.0)
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()

            if handle.isCancelled {
                onComplete(.cancelled)
                return
            }

            let stderrText = stderrCollector.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if finalResultStatus == "SUCCESS" || (finalResultStatus == nil && process.terminationStatus == 0) {
                let finalText: String
                if let response = finalResultResponse, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finalText = response
                } else {
                    finalText = accumulatedText
                }
                onComplete(.success(AgyChatTurnResult(
                    conversationID: capturedConversationID,
                    responseText: finalText
                )))
                return
            }

            if let errorMessage = finalResultError, !errorMessage.isEmpty {
                onComplete(.failure(errorMessage))
            } else if !stderrText.isEmpty {
                if AgentUsageSnapshot.isAgySignInMessage(stderrText) {
                    onComplete(.failure("Session `agy` non connectée. Authentifie-toi dans un terminal avec `agy`."))
                } else {
                    onComplete(.failure(stderrText))
                }
            } else {
                onComplete(.failure("`agy` s’est terminé avec le code \(process.terminationStatus)."))
            }
        }

        return handle
    }
}

private final class ProcessTurnHandle: ChatAgentTurnHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var finished = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        self.process = process
        return true
    }

    func markFinished() {
        lock.lock()
        finished = true
        process = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = finished ? nil : process
        lock.unlock()

        guard let running, running.isRunning else { return }
        let pid = running.processIdentifier
        if pid > 1 {
            ProcessTreeTerminator.terminate(
                rootPID: pid,
                initialSignal: SIGTERM,
                gracePeriod: 1.0
            )
        } else {
            running.terminate()
        }
    }
}

private final class StderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let maxBytes = 64 * 1024

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        let remaining = maxBytes - data.count
        guard remaining > 0 else { return }
        if chunk.count <= remaining {
            data.append(chunk)
        } else {
            data.append(chunk.prefix(remaining))
        }
    }

    func text() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

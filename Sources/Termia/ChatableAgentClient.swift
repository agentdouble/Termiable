import Darwin
import Foundation
import TerminalSession

struct ChatableTurnRequest: Sendable {
    let agent: SessionAgent
    let prompt: String
    let conversationID: String?
    let directory: String
    let connection: SSHConnection?
    let imagePaths: [String]

    init(
        agent: SessionAgent,
        prompt: String,
        conversationID: String?,
        directory: String,
        connection: SSHConnection?,
        imagePaths: [String] = []
    ) {
        self.agent = agent
        self.prompt = prompt
        self.conversationID = conversationID
        self.directory = directory
        self.connection = connection
        self.imagePaths = imagePaths
    }
}

struct ChatableTurnResult: Equatable, Sendable {
    let conversationID: String?
    let responseText: String
}

enum ChatableStreamUpdate: Equatable, Sendable {
    case conversationID(String)
    case textDelta(String)
    /// Live activity indicator shown while an agent invokes a tool (nil clears it).
    case activity(String?)
    /// Concise completed/started tool step recorded into the message trace.
    case activityLog(String)
}

enum ChatableTurnOutcome: Equatable, Sendable {
    case success(ChatableTurnResult)
    case failure(String)
    case cancelled
}

protocol ChatableTurnHandle: AnyObject {
    func cancel()
}

protocol ChatableAgentRunning: AnyObject {
    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle
}

// MARK: - Claude NDJSON Parser

/// Pure NDJSON parser for `claude -p --output-format stream-json --verbose --include-partial-messages`.
enum ClaudeStreamEvent: Equatable, Sendable {
    case session(String)
    case textDelta(String, sessionID: String?)
    case toolActivity(String?, log: String?, sessionID: String?)
    case assistantText(String, sessionID: String?)
    case result(sessionID: String?, isError: Bool, text: String?, error: String?)

    static func parse(line data: Data) -> ClaudeStreamEvent? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return nil
        }

        let sid = cleaned(json["session_id"] as? String)

        switch type {
        case "system":
            if let sid { return .session(sid) }
            return nil

        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = event["type"] as? String else { return nil }
            switch eventType {
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any],
                      let deltaType = delta["type"] as? String else { return nil }
                if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                    return .textDelta(text, sessionID: sid)
                }
                if deltaType == "thinking_delta" {
                    return .toolActivity("Réflexion…", log: nil, sessionID: sid)
                }
                return nil

            case "content_block_start":
                guard let block = event["content_block"] as? [String: Any],
                      let blockType = block["type"] as? String else { return nil }
                if blockType == "tool_use" {
                    let name = (block["name"] as? String) ?? "outil"
                    return .toolActivity(describeTool(name: name, input: nil), log: nil, sessionID: sid)
                }
                if blockType == "thinking" {
                    return .toolActivity("Réflexion…", log: nil, sessionID: sid)
                }
                return nil

            case "content_block_stop":
                return .toolActivity(nil, log: nil, sessionID: sid)

            default:
                return nil
            }

        case "assistant":
            guard let message = json["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return nil }
            for block in content {
                if (block["type"] as? String) == "tool_use" {
                    let name = (block["name"] as? String) ?? "outil"
                    let input = block["input"] as? [String: Any]
                    let desc = describeTool(name: name, input: input)
                    return .toolActivity(desc, log: desc, sessionID: sid)
                }
            }
            let textParts = content.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }
            let combined = textParts.joined()
            if !combined.isEmpty {
                return .assistantText(combined, sessionID: sid)
            }
            return nil

        case "result":
            let isError = (json["is_error"] as? Bool) ?? false
            let resultText = json["result"] as? String
            let errorsArray = (json["errors"] as? [String])?.joined(separator: "\n")
            let errorMessage: String?
            if isError {
                errorMessage = cleaned(resultText) ?? cleaned(errorsArray) ?? "Claude a retourné une erreur."
            } else {
                errorMessage = nil
            }
            return .result(sessionID: sid, isError: isError, text: resultText, error: errorMessage)

        default:
            return nil
        }
    }

    static func describeTool(name: String, input: [String: Any]?) -> String {
        let lower = name.lowercased()
        let pathParam = (input?["file_path"] as? String)
            ?? (input?["path"] as? String)
            ?? (input?["notebook_path"] as? String)
        let basename = pathParam.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }

        switch lower {
        case "read":
            return basename.map { "Lecture de \($0)…" } ?? "Lecture d’un fichier…"
        case "edit", "multiedit", "write", "notebookedit":
            return basename.map { "Modification de \($0)…" } ?? "Modification d’un fichier…"
        case "grep":
            if let pattern = input?["pattern"] as? String, !pattern.isEmpty {
                return "Recherche « \(truncate(pattern, limit: 28)) »…"
            }
            return "Recherche dans le code…"
        case "glob":
            if let pattern = input?["pattern"] as? String, !pattern.isEmpty {
                return "Exploration \(truncate(pattern, limit: 28))…"
            }
            return "Exploration des fichiers…"
        case "bash":
            if let cmd = input?["command"] as? String, !cmd.isEmpty {
                let firstLine = cmd.components(separatedBy: .newlines).first ?? cmd
                return "Commande : \(truncate(firstLine, limit: 42))"
            }
            return "Exécution d’une commande…"
        case "websearch", "webfetch":
            return "Recherche en ligne…"
        case "agent", "task":
            return "Sous-agent…"
        default:
            return "Action : \(name)…"
        }
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }
}

// MARK: - Codex NDJSON Parser

/// Pure NDJSON parser for `codex exec --json` and `codex exec resume <id> --json`.
enum CodexStreamEvent: Equatable, Sendable {
    case threadStarted(String)
    case text(String)
    case toolActivity(String?, log: String?)
    case turnCompleted
    case turnFailed(String)
    case error(String)

    static func parse(line data: Data) -> CodexStreamEvent? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return nil
        }

        switch type {
        case "thread.started":
            if let id = cleaned(json["thread_id"] as? String) {
                return .threadStarted(id)
            }
            return nil

        case "item.started", "item.updated", "item.completed":
            guard let item = json["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return nil }
            let isCompleted = (type == "item.completed")

            switch itemType {
            case "agent_message":
                guard isCompleted else { return nil }
                if let text = item["text"] as? String, !text.isEmpty {
                    return .text(text)
                }
                if let content = item["content"] as? [[String: Any]] {
                    let combined = content.compactMap { $0["text"] as? String }.joined()
                    if !combined.isEmpty { return .text(combined) }
                }
                return nil

            case "command_execution":
                let command = (item["command"] as? String) ?? ""
                let shortCmd = truncate(command.components(separatedBy: .newlines).first ?? command, limit: 42)
                let label = shortCmd.isEmpty ? "Exécution d’une commande…" : "Commande : \(shortCmd)"
                return .toolActivity(isCompleted ? nil : label, log: isCompleted ? label : nil)

            case "file_change":
                let changes = item["changes"] as? [[String: Any]]
                let firstPath = changes?.first?["path"] as? String
                let basename = firstPath.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
                let label = basename.map { "Modification de \($0)" } ?? "Modification de fichiers"
                return .toolActivity(isCompleted ? nil : "\(label)…", log: isCompleted ? label : nil)

            case "mcp_tool_call":
                let toolName = (item["tool"] as? String) ?? (item["name"] as? String) ?? "outil MCP"
                let label = "Outil : \(toolName)"
                return .toolActivity(isCompleted ? nil : "\(label)…", log: isCompleted ? label : nil)

            case "web_search":
                let query = cleaned(item["query"] as? String)
                let label = query.map { "Recherche « \(truncate($0, limit: 30)) »" } ?? "Recherche en ligne"
                return .toolActivity(isCompleted ? nil : "\(label)…", log: isCompleted ? label : nil)

            case "reasoning":
                return .toolActivity(isCompleted ? nil : "Réflexion…", log: nil)

            default:
                return nil
            }

        case "turn.completed":
            return .turnCompleted

        case "turn.failed":
            let errObj = json["error"] as? [String: Any]
            let msg = cleaned(errObj?["message"] as? String) ?? cleaned(json["message"] as? String) ?? "Codex a échoué."
            return .turnFailed(msg)

        case "error":
            if let msg = cleaned(json["message"] as? String) {
                return .error(msg)
            }
            return nil

        default:
            return nil
        }
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }
}

// MARK: - Unified Local & SSH CLI Runner

/// Executes `agy`, `claude`, or `codex` in streaming NDJSON mode locally or over SSH.
final class ChatableCLIClient: ChatableAgentRunning {
    private let resolveExecutable: @Sendable (SessionAgent) -> URL?
    private let baseEnvironment: @Sendable () -> [String: String]

    init(
        resolveExecutable: @escaping @Sendable (SessionAgent) -> URL? = { agent in
            UsageCommand.executable(named: agent.rawValue)
        },
        baseEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    ) {
        self.resolveExecutable = resolveExecutable
        self.baseEnvironment = baseEnvironment
    }

    static func promptWithImageContext(_ prompt: String, imagePaths: [String], agent: SessionAgent) -> String {
        let valid = imagePaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else { return prompt }
        let base = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrompt = base.isEmpty ? "Analyse l’image jointe." : base
        if agent == .codex {
            return effectivePrompt
        }
        let list = valid.map { "- \($0)" }.joined(separator: "\n")
        return """
        [Image(s) jointe(s) par l’utilisateur — lis/inspecte ces fichiers directement :]
        \(list)

        \(effectivePrompt)
        """
    }

    static func localArguments(for request: ChatableTurnRequest) -> (arguments: [String], stdinPrompt: String?) {
        let cid = request.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validCID = (cid?.isEmpty == false) ? cid : nil
        let validImages = request.imagePaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let attachmentDirs = Array(Set(validImages.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().path
        })).sorted()
        let finalPrompt = promptWithImageContext(request.prompt, imagePaths: validImages, agent: request.agent)

        switch request.agent {
        case .agy:
            var args = ["--output-format", "stream-json"]
            if let validCID { args += ["--conversation", validCID] }
            for dir in attachmentDirs {
                args += ["--add-dir", dir]
            }
            args += ["-p", finalPrompt]
            return (args, nil)

        case .claude:
            var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages"]
            if let validCID { args += ["--resume", validCID] }
            for dir in attachmentDirs {
                args += ["--add-dir", dir]
            }
            args += ["--", finalPrompt]
            return (args, nil)

        case .codex:
            var args: [String]
            if let validCID {
                args = ["exec", "resume", validCID, "--json", "--skip-git-repo-check"]
            } else {
                args = ["exec", "--json", "--skip-git-repo-check", "-C", request.directory]
            }
            for image in validImages {
                args += ["-i", image]
            }
            args.append("-")
            return (args, finalPrompt)
        }
    }

    /// Builds a remote command executed over non-interactive SSH.
    /// The prompt is delivered on `stdin` so arbitrary multiline text never suffers shell quoting issues.
    static func remoteCommand(for request: ChatableTurnRequest, remoteImagePaths: [String] = []) -> String {
        let cid = request.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let imagesJSON = (try? String(data: JSONSerialization.data(withJSONObject: remoteImagePaths), encoding: .utf8)) ?? "[]"
        let pythonLauncher = """
        import json, os, shutil, subprocess, sys
        agent, directory, cid, images_json = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
        images = [p for p in json.loads(images_json) if p]
        prompt = sys.stdin.read()
        target = os.path.expanduser(directory)
        if not os.path.isdir(target):
            sys.stderr.write(f"Dossier introuvable : {target}\\n")
            raise SystemExit(1)
        os.chdir(target)
        exe = shutil.which(agent)
        if not exe:
            sys.stderr.write(f"La commande `{agent}` est introuvable sur cette machine.\\n")
            raise SystemExit(127)
        add_dirs = sorted({os.path.dirname(p) for p in images if os.path.dirname(p)})
        if agent == "agy":
            argv = [exe, "--output-format", "stream-json"]
            if cid:
                argv += ["--conversation", cid]
            for d in add_dirs:
                argv += ["--add-dir", d]
            argv += ["-p", prompt]
            devnull = os.open(os.devnull, os.O_RDONLY)
            os.dup2(devnull, 0)
            os.close(devnull)
            os.execv(exe, argv)
        elif agent == "claude":
            argv = [exe, "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages"]
            if cid:
                argv += ["--resume", cid]
            for d in add_dirs:
                argv += ["--add-dir", d]
            argv += ["--", prompt]
            devnull = os.open(os.devnull, os.O_RDONLY)
            os.dup2(devnull, 0)
            os.close(devnull)
            os.execv(exe, argv)
        elif agent == "codex":
            if cid:
                argv = [exe, "exec", "resume", cid, "--json", "--skip-git-repo-check"]
            else:
                argv = [exe, "exec", "--json", "--skip-git-repo-check", "-C", target]
            for img in images:
                argv += ["-i", img]
            argv.append("-")
            p = subprocess.Popen(argv, stdin=subprocess.PIPE)
            assert p.stdin is not None
            p.stdin.write(prompt.encode("utf-8"))
            p.stdin.close()
            raise SystemExit(p.wait())
        else:
            sys.stderr.write(f"Agent inconnu : {agent}\\n")
            raise SystemExit(2)
        """
        let envPrefix = RemoteExecution.pathSetup
            + "export AGY_CLI_DISABLE_AUTO_UPDATE=true AGY_CLI_FORCE_FILE_TOKEN_STORAGE=\"${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-1}\"; "
        return envPrefix + ShellQuote.command(["python3", "-c", pythonLauncher, request.agent.rawValue, request.directory, cid, imagesJSON])
    }

    private static func uploadRemoteImages(_ localPaths: [String], to connection: SSHConnection) throws -> [String] {
        var uploaded: [String] = []
        for path in localPaths {
            let url = URL(fileURLWithPath: path)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
            let remoteFilename = "\(UUID().uuidString.lowercased()).\(ext)"
            let uploadScript = """
            import os, sys
            root = os.path.expanduser("~/.local/state/termish/chatable-attachments")
            os.makedirs(root, mode=0o700, exist_ok=True)
            dest = os.path.join(root, sys.argv[1])
            with open(dest, "wb") as f:
                f.write(sys.stdin.buffer.read())
            print(dest)
            """
            let out = try RemoteExecution.run(
                connection,
                command: ShellQuote.command(["python3", "-c", uploadScript, remoteFilename]),
                timeout: 30,
                input: data
            )
            let remotePath = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remotePath.isEmpty {
                uploaded.append(remotePath)
            }
        }
        return uploaded
    }

    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let handle = ChatableProcessTurnHandle()
        let executableResolver = resolveExecutable
        let envProvider = baseEnvironment

        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            var stdinDataToWrite: Data?

            if let connection = request.connection {
                do {
                    let valid = try connection.validated()
                    let remoteImages: [String]
                    if !request.imagePaths.isEmpty {
                        onUpdate(.activity("Envoi de l’image…"))
                        remoteImages = try Self.uploadRemoteImages(request.imagePaths, to: valid)
                        onUpdate(.activity(nil))
                    } else {
                        remoteImages = []
                    }
                    let remotePrompt = Self.promptWithImageContext(request.prompt, imagePaths: remoteImages, agent: request.agent)
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    process.arguments = valid.arguments(interactive: false) + [Self.remoteCommand(for: request, remoteImagePaths: remoteImages)]
                    process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                    stdinDataToWrite = Data(remotePrompt.utf8)
                } catch {
                    onComplete(.failure("Connexion SSH invalide : \(error.localizedDescription)"))
                    return
                }
            } else {
                guard let executable = executableResolver(request.agent) else {
                    onComplete(.failure("La commande `\(request.agent.rawValue)` est introuvable sur ce Mac."))
                    return
                }
                var isDir = ObjCBool(false)
                let expandedDir = (request.directory as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir), isDir.boolValue else {
                    onComplete(.failure("Dossier introuvable : \(request.directory)"))
                    return
                }
                let built = Self.localArguments(for: request)
                process.executableURL = executable
                process.arguments = built.arguments
                process.currentDirectoryURL = URL(fileURLWithPath: expandedDir)
                process.environment = AgyChatClient.enrichedEnvironment(from: envProvider())
                if let promptStdin = built.stdinPrompt {
                    stdinDataToWrite = Data(promptStdin.utf8)
                }
            }

            let stdinPipe: Pipe?
            if stdinDataToWrite != nil {
                let pipe = Pipe()
                process.standardInput = pipe
                stdinPipe = pipe
            } else {
                process.standardInput = FileHandle.nullDevice
                stdinPipe = nil
            }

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
                onComplete(.failure("Impossible de lancer `\(request.agent.rawValue)` : \(error.localizedDescription)"))
                return
            }

            if let stdinPipe, let data = stdinDataToWrite {
                DispatchQueue.global(qos: .userInitiated).async {
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
                    try? stdinPipe.fileHandleForWriting.close()
                }
            }

            let stderrCollector = ChatableStderrCollector()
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
            var finalResultSuccess: Bool?
            var finalResultResponse: String?
            var finalResultError: String?
            var claudeStreamedAnyDelta = false
            var lastLoggedActivity: String?

            func updateConversationID(_ cid: String?) {
                guard let cid, !cid.isEmpty, capturedConversationID != cid else { return }
                capturedConversationID = cid
                onUpdate(.conversationID(cid))
            }

            func recordActivityLog(_ label: String?) {
                guard let label, !label.isEmpty, label != lastLoggedActivity else { return }
                lastLoggedActivity = label
                onUpdate(.activityLog(label))
            }

            func handleLine(_ lineData: Data) {
                switch request.agent {
                case .agy:
                    guard let parsed = AgyStreamEvent.parse(line: lineData) else { return }
                    switch parsed {
                    case .initialized(let cid):
                        updateConversationID(cid)
                    case .textDelta(let delta, let cid):
                        updateConversationID(cid)
                        accumulatedText.append(delta)
                        onUpdate(.activity(nil))
                        onUpdate(.textDelta(delta))
                    case .toolActivity(let label, let cid):
                        updateConversationID(cid)
                        onUpdate(.activity(label))
                        recordActivityLog(label)
                    case .result(let cid, let status, let response, let error):
                        updateConversationID(cid)
                        finalResultSuccess = (status == "SUCCESS")
                        finalResultResponse = response
                        finalResultError = error
                    }

                case .claude:
                    guard let parsed = ClaudeStreamEvent.parse(line: lineData) else { return }
                    switch parsed {
                    case .session(let sid):
                        updateConversationID(sid)
                    case .textDelta(let delta, let sid):
                        updateConversationID(sid)
                        claudeStreamedAnyDelta = true
                        accumulatedText.append(delta)
                        onUpdate(.activity(nil))
                        onUpdate(.textDelta(delta))
                    case .toolActivity(let label, let log, let sid):
                        updateConversationID(sid)
                        onUpdate(.activity(label))
                        recordActivityLog(log)
                    case .assistantText(let text, let sid):
                        updateConversationID(sid)
                        if !claudeStreamedAnyDelta {
                            if !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") {
                                accumulatedText.append("\n\n")
                                onUpdate(.textDelta("\n\n"))
                            }
                            accumulatedText.append(text)
                            onUpdate(.textDelta(text))
                        }
                    case .result(let sid, let isError, let text, let error):
                        updateConversationID(sid)
                        finalResultSuccess = !isError
                        if !isError { finalResultResponse = text }
                        if isError { finalResultError = error }
                    }

                case .codex:
                    guard let parsed = CodexStreamEvent.parse(line: lineData) else { return }
                    switch parsed {
                    case .threadStarted(let tid):
                        updateConversationID(tid)
                    case .text(let text):
                        if !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") {
                            accumulatedText.append("\n\n")
                            onUpdate(.textDelta("\n\n"))
                        }
                        accumulatedText.append(text)
                        onUpdate(.activity(nil))
                        onUpdate(.textDelta(text))
                    case .toolActivity(let label, let log):
                        onUpdate(.activity(label))
                        recordActivityLog(log)
                    case .turnCompleted:
                        finalResultSuccess = true
                    case .turnFailed(let msg):
                        finalResultSuccess = false
                        finalResultError = msg
                    case .error(let msg):
                        if finalResultError == nil {
                            finalResultError = msg
                        }
                    }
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
            let succeeded = (finalResultSuccess == true) || (finalResultSuccess == nil && process.terminationStatus == 0)

            if succeeded {
                let finalText: String
                if !accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finalText = accumulatedText
                } else if let response = finalResultResponse, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finalText = response
                } else {
                    finalText = accumulatedText
                }
                onComplete(.success(ChatableTurnResult(
                    conversationID: capturedConversationID,
                    responseText: finalText
                )))
                return
            }

            if let errorMessage = finalResultError, !errorMessage.isEmpty {
                onComplete(.failure(errorMessage))
            } else if !stderrText.isEmpty {
                if request.agent == .agy && AgentUsageSnapshot.isAgySignInMessage(stderrText) {
                    onComplete(.failure("Session `agy` non connectée. Authentifie-toi dans un terminal avec `agy`."))
                } else {
                    onComplete(.failure(stderrText))
                }
            } else {
                onComplete(.failure("`\(request.agent.rawValue)` s’est terminé avec le code \(process.terminationStatus)."))
            }
        }

        return handle
    }
}

private final class ChatableProcessTurnHandle: ChatableTurnHandle, @unchecked Sendable {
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

private final class ChatableStderrCollector: @unchecked Sendable {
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

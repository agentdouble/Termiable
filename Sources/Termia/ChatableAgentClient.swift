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
    let model: String?
    let effort: String?

    init(
        agent: SessionAgent,
        prompt: String,
        conversationID: String?,
        directory: String,
        connection: SSHConnection?,
        imagePaths: [String] = [],
        model: String? = nil,
        effort: String? = nil
    ) {
        self.agent = agent
        self.prompt = prompt
        self.conversationID = conversationID
        self.directory = directory
        self.connection = connection
        self.imagePaths = imagePaths
        self.model = model
        self.effort = effort
    }
}

struct ChatableTurnResult: Equatable, Sendable {
    let conversationID: String?
    let responseText: String
    let usage: ChatableUsageSummary?
    let promptChoices: [ChatableQuestionPrompt]

    init(
        conversationID: String?,
        responseText: String,
        usage: ChatableUsageSummary? = nil,
        promptChoices: [ChatableQuestionPrompt] = []
    ) {
        self.conversationID = conversationID
        self.responseText = responseText
        self.usage = usage
        self.promptChoices = promptChoices
    }
}

enum ChatableStreamUpdate: Equatable, Sendable {
    case conversationID(String)
    case textDelta(String)
    /// Live current action shown while an agent is working (replaces previous action; nil clears it).
    case activity(String?)
    /// Live output/preview returned by the agent while working (shown ONLY during the active turn, never saved on completed messages).
    case liveOutput(String?)
    /// Concise completed/started tool step recorded into the message trace.
    case activityLog(String)
    /// Token / context usage reported during or at the end of a turn.
    case usage(ChatableUsageSummary)
    /// Interactive choices emitted by `ask_question` / `AskUserQuestion`.
    case questionPrompts([ChatableQuestionPrompt])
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

// MARK: - Rich AGY NDJSON Parser (Chatable)

/// Enriched NDJSON parser for `agy --output-format stream-json` that surfaces exact tool parameters
/// and live tool output while the agent is working.
enum ChatableAgyStreamEvent: Equatable, Sendable {
    case initialized(conversationID: String?)
    case textDelta(String, conversationID: String?)
    case toolActive(label: String, conversationID: String?)
    case toolDone(label: String?, output: String?, conversationID: String?)
    case questionPrompts([ChatableQuestionPrompt], conversationID: String?)
    case usage(ChatableUsageSummary, conversationID: String?)
    case result(conversationID: String?, status: String, response: String?, error: String?, usage: ChatableUsageSummary?)

    static func parse(line data: Data) -> ChatableAgyStreamEvent? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = json["event"] as? String else {
            return nil
        }

        switch event {
        case "init":
            let cid = cleaned((json["conversation_id"] as? String)
                ?? ((json["init"] as? [String: Any])?["conversation_id"] as? String))
            return .initialized(conversationID: cid)

        case "step_update":
            guard let update = json["step_update"] as? [String: Any] else { return nil }
            let cid = cleaned(update["conversation_id"] as? String)
            let stepType = (update["step_type"] as? String ?? "").lowercased()
            let state = (update["state"] as? String ?? "").uppercased()

            if stepType == "agent_response" {
                if let delta = update["text_delta"] as? String, !delta.isEmpty {
                    return .textDelta(delta, conversationID: cid)
                }
                if let parsedUsage = parseUsageDict(update["usage"] as? [String: Any]) {
                    return .usage(parsedUsage, conversationID: cid)
                }
                return nil
            }
            if stepType == "tool" {
                let info = update["tool_info"] as? [String: Any]
                let toolName = (update["tool_name"] as? String)
                    ?? (info?["name"] as? String)
                    ?? "outil"
                let params = info?["parameters"] as? [String: Any]
                if toolName.lowercased() == "ask_question" {
                    let prompts = ChatableQuestionDetector.parseStructuredQuestions(from: params)
                    if !prompts.isEmpty {
                        return .questionPrompts(prompts, conversationID: cid)
                    }
                }
                let label = describeTool(name: toolName, parameters: params)
                if state == "ACTIVE" {
                    return .toolActive(label: label, conversationID: cid)
                } else if state == "DONE" {
                    let output = previewOutput(info?["output"] as? String)
                    return .toolDone(label: label, output: output, conversationID: cid)
                }
            }
            if let parsedUsage = parseUsageDict(update["usage"] as? [String: Any]) {
                return .usage(parsedUsage, conversationID: cid)
            }
            return nil

        case "result":
            guard let result = json["result"] as? [String: Any] else { return nil }
            let cid = cleaned((result["conversation_id"] as? String) ?? (json["conversation_id"] as? String))
            let status = (result["status"] as? String ?? "SUCCESS").uppercased()
            let response = result["response"] as? String
            let error = cleaned((result["error"] as? String) ?? (result["message"] as? String))
            let usage = parseUsageDict((result["usage"] as? [String: Any])
                ?? (result["stats"] as? [String: Any])
                ?? (json["usage"] as? [String: Any]),
                extraCost: (result["cost_usd"] as? Double) ?? (result["total_cost_usd"] as? Double))
            return .result(conversationID: cid, status: status, response: response, error: error, usage: usage)

        default:
            return nil
        }
    }

    static func parseUsageDict(
        _ dict: [String: Any]?,
        extraCost: Double? = nil,
        contextWindow: Int? = nil,
        cachedIncludedInInput: Bool = false
    ) -> ChatableUsageSummary? {
        guard dict != nil || extraCost != nil else { return nil }
        let rawInput = intValue(dict?["input_tokens"])
            ?? intValue(dict?["prompt_tokens"])
            ?? 0
        let output = intValue(dict?["output_tokens"])
            ?? intValue(dict?["completion_tokens"])
            ?? 0
        let cached = (intValue(dict?["cached_input_tokens"])
            ?? intValue(dict?["cache_read_input_tokens"])
            ?? intValue(dict?["cache_read_tokens"])
            ?? intValue(dict?["cached_tokens"])
            ?? 0)
            + (intValue(dict?["cache_creation_input_tokens"]) ?? 0)
        let cost = extraCost
            ?? doubleValue(dict?["cost_usd"])
            ?? doubleValue(dict?["total_cost_usd"])
        let window = contextWindow
            ?? intValue(dict?["context_window"])
            ?? intValue(dict?["contextWindow"])
        let summary = ChatableUsageSummary(
            inputTokens: rawInput,
            outputTokens: output,
            cachedInputTokens: cached,
            costUSD: cost,
            contextWindow: window,
            cachedIncludedInInput: cachedIncludedInInput ? true : nil
        )
        return summary.hasData ? summary : nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let v = raw as? NSNumber { return v.intValue }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let v = raw as? Double { return v }
        if let v = raw as? NSNumber { return v.doubleValue }
        return nil
    }

    static func describeTool(name: String, parameters: [String: Any]?) -> String {
        let lower = name.lowercased()
        let pathParam = (parameters?["Path"] as? String)
            ?? (parameters?["path"] as? String)
            ?? (parameters?["AbsolutePath"] as? String)
            ?? (parameters?["TargetFile"] as? String)
            ?? (parameters?["DirectoryPath"] as? String)
            ?? (parameters?["SearchPath"] as? String)
        let basename = pathParam.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }

        switch lower {
        case "read_file", "view_file":
            return basename.map { "Lecture de \($0)" } ?? "Lecture d’un fichier"
        case "write_file", "write_to_file":
            return basename.map { "Écriture de \($0)" } ?? "Écriture d’un fichier"
        case "edit_file", "replace_file_content", "multi_replace_file_content", "sed_file":
            return basename.map { "Modification de \($0)" } ?? "Modification d’un fichier"
        case "grep_search":
            if let query = (parameters?["Query"] as? String) ?? (parameters?["query"] as? String), !query.isEmpty {
                return "Recherche « \(truncate(query, limit: 30)) »"
            }
            return "Recherche dans le code"
        case "find_by_name", "list_dir":
            return basename.map { "Exploration de \($0)" } ?? "Exploration des fichiers"
        case "run_command":
            if let cmd = (parameters?["CommandLine"] as? String) ?? (parameters?["command"] as? String), !cmd.isEmpty {
                let firstLine = cmd.components(separatedBy: .newlines).first ?? cmd
                return "Commande : \(truncate(firstLine, limit: 48))"
            }
            return "Exécution d’une commande"
        case "search_web", "read_url_content":
            return "Recherche en ligne"
        default:
            return name
        }
    }

    static func previewOutput(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let lines = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return nil }
        let tail = lines.suffix(6).map { truncate($0, limit: 120) }
        return tail.joined(separator: "\n")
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

// MARK: - Claude NDJSON Parser

/// Pure NDJSON parser for `claude -p --output-format stream-json --verbose --include-partial-messages`.
enum ClaudeStreamEvent: Equatable, Sendable {
    case session(String)
    case textDelta(String, sessionID: String?)
    case toolActivity(String?, log: String?, sessionID: String?)
    case toolOutput(String, sessionID: String?)
    case questionPrompts([ChatableQuestionPrompt], sessionID: String?)
    case assistantText(String, sessionID: String?, usage: ChatableUsageSummary?)
    case result(sessionID: String?, isError: Bool, text: String?, error: String?, usage: ChatableUsageSummary?)

    static func parse(line data: Data) -> ClaudeStreamEvent? {
        parseAll(line: data).first
    }

    static func parseAll(line data: Data) -> [ClaudeStreamEvent] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return []
        }

        let sid = cleaned(json["session_id"] as? String)

        switch type {
        case "system":
            if let sid { return [.session(sid)] }
            return []

        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = event["type"] as? String else { return [] }
            switch eventType {
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any],
                      let deltaType = delta["type"] as? String else { return [] }
                if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                    return [.textDelta(text, sessionID: sid)]
                }
                if deltaType == "thinking_delta" {
                    return [.toolActivity("Réflexion…", log: nil, sessionID: sid)]
                }
                return []

            case "content_block_start":
                guard let block = event["content_block"] as? [String: Any],
                      let blockType = block["type"] as? String else { return [] }
                if blockType == "tool_use" {
                    let name = (block["name"] as? String) ?? "outil"
                    return [.toolActivity(describeTool(name: name, input: nil), log: nil, sessionID: sid)]
                }
                if blockType == "thinking" {
                    return [.toolActivity("Réflexion…", log: nil, sessionID: sid)]
                }
                return []

            case "content_block_stop":
                return [.toolActivity(nil, log: nil, sessionID: sid)]

            default:
                return []
            }

        case "assistant":
            guard let message = json["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            let msgUsage = ChatableAgyStreamEvent.parseUsageDict(message["usage"] as? [String: Any])
            var events: [ClaudeStreamEvent] = []
            for block in content {
                if (block["type"] as? String) == "tool_use" {
                    let name = (block["name"] as? String) ?? "outil"
                    let input = block["input"] as? [String: Any]
                    if name.lowercased() == "askuserquestion" || name.lowercased() == "ask_question" {
                        let prompts = ChatableQuestionDetector.parseStructuredQuestions(from: input)
                        if !prompts.isEmpty {
                            events.append(.questionPrompts(prompts, sessionID: sid))
                            continue
                        }
                    }
                    let desc = describeTool(name: name, input: input)
                    events.append(.toolActivity(desc, log: desc, sessionID: sid))
                }
            }
            let textParts = content.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }
            let combined = textParts.joined()
            if !combined.isEmpty || msgUsage != nil {
                events.append(.assistantText(combined, sessionID: sid, usage: msgUsage))
            }
            return events

        case "user":
            guard let message = json["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            for block in content where (block["type"] as? String) == "tool_result" {
                let rawText: String?
                if let str = block["content"] as? String {
                    rawText = str
                } else if let nested = block["content"] as? [[String: Any]] {
                    rawText = nested.compactMap { $0["text"] as? String }.joined(separator: "\n")
                } else {
                    rawText = nil
                }
                if let preview = ChatableAgyStreamEvent.previewOutput(rawText) {
                    return [.toolOutput(preview, sessionID: sid)]
                }
            }
            return []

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
            let cost = (json["total_cost_usd"] as? Double) ?? (json["cost_usd"] as? Double)
            var contextWindow: Int?
            if let modelUsage = json["modelUsage"] as? [String: Any] {
                for value in modelUsage.values {
                    if let modelDict = value as? [String: Any],
                       let cw = modelDict["contextWindow"] as? Int, cw > 0 {
                        contextWindow = cw
                        break
                    }
                }
            }
            let usage = ChatableAgyStreamEvent.parseUsageDict(
                json["usage"] as? [String: Any],
                extraCost: cost,
                contextWindow: contextWindow
            )
            return [.result(sessionID: sid, isError: isError, text: resultText, error: errorMessage, usage: usage)]

        default:
            return []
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
    case toolOutput(String)
    case turnCompleted(usage: ChatableUsageSummary?)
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
                if isCompleted, let preview = ChatableAgyStreamEvent.previewOutput(item["aggregated_output"] as? String) {
                    return .toolOutput(preview)
                }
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
            let usage = ChatableAgyStreamEvent.parseUsageDict(
                json["usage"] as? [String: Any],
                cachedIncludedInInput: true
            )
            return .turnCompleted(usage: usage)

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
        let validModel = request.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let validEffort = request.effort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let validImages = request.imagePaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let attachmentDirs = Array(Set(validImages.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().path
        })).sorted()
        let finalPrompt = promptWithImageContext(request.prompt, imagePaths: validImages, agent: request.agent)

        switch request.agent {
        case .agy:
            var args = ["--output-format", "stream-json"]
            if let validCID { args += ["--conversation", validCID] }
            if let validModel { args += ["--model", validModel] }
            if let validEffort { args += ["--effort", validEffort] }
            for dir in attachmentDirs {
                args += ["--add-dir", dir]
            }
            args += ["-p", finalPrompt]
            return (args, nil)

        case .claude:
            var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages"]
            if let validCID { args += ["--resume", validCID] }
            if let validModel { args += ["--model", validModel] }
            if let validEffort { args += ["--effort", validEffort] }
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
                let expandedDir = (request.directory as NSString).expandingTildeInPath
                args = ["exec", "--json", "--skip-git-repo-check", "-C", expandedDir]
            }
            if let validModel { args += ["-m", validModel] }
            if let validEffort { args += ["-c", "model_reasoning_effort=\"\(validEffort)\""] }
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
        let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effort = request.effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let imagesJSON = (try? String(data: JSONSerialization.data(withJSONObject: remoteImagePaths), encoding: .utf8)) ?? "[]"
        let pythonLauncher = """
        import json, os, shutil, subprocess, sys
        agent, directory, cid, images_json, model, effort = sys.argv[1:7]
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
            if model:
                argv += ["--model", model]
            if effort:
                argv += ["--effort", effort]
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
            if model:
                argv += ["--model", model]
            if effort:
                argv += ["--effort", effort]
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
            if model:
                argv += ["-m", model]
            if effort:
                argv += ["-c", f'model_reasoning_effort="{effort}"']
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
        return envPrefix + ShellQuote.command(["python3", "-c", pythonLauncher, request.agent.rawValue, request.directory, cid, imagesJSON, model, effort])
    }

    private static func uploadRemoteImages(
        _ localPaths: [String],
        to connection: SSHConnection,
        isCancelled: () -> Bool = { false }
    ) throws -> [String] {
        var uploaded: [String] = []
        for path in localPaths {
            if isCancelled() { return uploaded }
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
                    if handle.isCancelled {
                        onComplete(.cancelled)
                        return
                    }
                    let valid = try connection.validated()
                    let remoteImages: [String]
                    if !request.imagePaths.isEmpty {
                        onUpdate(.activity("Envoi de l’image…"))
                        remoteImages = try Self.uploadRemoteImages(request.imagePaths, to: valid, isCancelled: { handle.isCancelled })
                        onUpdate(.activity(nil))
                        if handle.isCancelled {
                            onComplete(.cancelled)
                            return
                        }
                    } else {
                        remoteImages = []
                    }
                    let remotePrompt = Self.promptWithImageContext(request.prompt, imagePaths: remoteImages, agent: request.agent)
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    process.arguments = valid.arguments(interactive: false) + [Self.remoteCommand(for: request, remoteImagePaths: remoteImages)]
                    process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                    stdinDataToWrite = Data(remotePrompt.utf8)
                } catch {
                    if handle.isCancelled {
                        onComplete(.cancelled)
                        return
                    }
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

            do {
                guard try handle.launch(process: process) else {
                    onComplete(.cancelled)
                    return
                }
            } catch {
                onComplete(.failure("Impossible de lancer `\(request.agent.rawValue)` : \(error.localizedDescription)"))
                return
            }

            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()

            if let stdinPipe, let data = stdinDataToWrite {
                let writeHandle = stdinPipe.fileHandleForWriting
                _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
                DispatchQueue.global(qos: .userInitiated).async {
                    try? writeHandle.write(contentsOf: data)
                    try? writeHandle.close()
                }
            }

            let stderrCollector = ChatableStderrCollector()
            let stderrReader = StreamingPipeReader(
                pipe: stderrPipe,
                label: "com.agentdouble.termia.chatable.stderr"
            ) { chunk in
                stderrCollector.append(chunk)
            }

            var capturedConversationID = request.conversationID
            var accumulatedText = ""
            var finalResultSuccess: Bool?
            var finalResultResponse: String?
            var finalResultError: String?
            var capturedUsage: ChatableUsageSummary?
            var capturedPrompts: [ChatableQuestionPrompt] = []
            var claudeStreamedAnyDelta = false
            var sawToolSinceLastText = false
            var lastLoggedActivity: String?

            func updateConversationID(_ cid: String?) {
                guard let cid, !cid.isEmpty, capturedConversationID != cid else { return }
                capturedConversationID = cid
                onUpdate(.conversationID(cid))
            }

            func recordUsage(_ next: ChatableUsageSummary?) {
                guard let next, next.hasData else { return }
                capturedUsage = capturedUsage?.merged(with: next) ?? next
                if let merged = capturedUsage {
                    onUpdate(.usage(merged))
                }
            }

            func recordActivityLog(_ label: String?) {
                guard let label, !label.isEmpty, label != lastLoggedActivity else { return }
                lastLoggedActivity = label
                onUpdate(.activityLog(label))
            }

            func appendStreamedDelta(_ delta: String) {
                if sawToolSinceLastText && !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") && !delta.hasPrefix("\n") {
                    accumulatedText.append("\n\n")
                    onUpdate(.textDelta("\n\n"))
                }
                sawToolSinceLastText = false
                accumulatedText.append(delta)
                onUpdate(.activity(nil))
                onUpdate(.liveOutput(nil))
                onUpdate(.textDelta(delta))
            }

            func handleLine(_ lineData: Data) {
                switch request.agent {
                case .agy:
                    guard let parsed = ChatableAgyStreamEvent.parse(line: lineData) else { return }
                    switch parsed {
                    case .initialized(let cid):
                        updateConversationID(cid)
                    case .textDelta(let delta, let cid):
                        updateConversationID(cid)
                        appendStreamedDelta(delta)
                    case .toolActive(let label, let cid):
                        updateConversationID(cid)
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        onUpdate(.activity(label))
                    case .toolDone(let label, let output, let cid):
                        updateConversationID(cid)
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        if let output, !output.isEmpty {
                            onUpdate(.activity(label))
                            onUpdate(.liveOutput(output))
                        } else {
                            onUpdate(.activity(nil))
                        }
                    case .questionPrompts(let prompts, let cid):
                        updateConversationID(cid)
                        capturedPrompts = prompts
                        onUpdate(.questionPrompts(prompts))
                    case .usage(let usage, let cid):
                        updateConversationID(cid)
                        recordUsage(usage)
                    case .result(let cid, let status, let response, let error, let usage):
                        updateConversationID(cid)
                        recordUsage(usage)
                        finalResultSuccess = (status == "SUCCESS")
                        finalResultResponse = response
                        finalResultError = error
                    }

                case .claude:
                    let events = ClaudeStreamEvent.parseAll(line: lineData)
                    for parsed in events {
                        switch parsed {
                        case .session(let sid):
                            updateConversationID(sid)
                        case .textDelta(let delta, let sid):
                            updateConversationID(sid)
                            claudeStreamedAnyDelta = true
                            appendStreamedDelta(delta)
                        case .toolActivity(let label, let log, let sid):
                            updateConversationID(sid)
                            if label != nil, !accumulatedText.isEmpty { sawToolSinceLastText = true }
                            onUpdate(.activity(label))
                            recordActivityLog(log)
                        case .toolOutput(let output, let sid):
                            updateConversationID(sid)
                            if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                            onUpdate(.liveOutput(output))
                        case .questionPrompts(let prompts, let sid):
                            updateConversationID(sid)
                            capturedPrompts = prompts
                            onUpdate(.questionPrompts(prompts))
                        case .assistantText(let text, let sid, let usage):
                            updateConversationID(sid)
                            recordUsage(usage)
                            if !claudeStreamedAnyDelta && !text.isEmpty {
                                if !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") {
                                    accumulatedText.append("\n\n")
                                    onUpdate(.textDelta("\n\n"))
                                }
                                sawToolSinceLastText = false
                                accumulatedText.append(text)
                                onUpdate(.textDelta(text))
                            }
                        case .result(let sid, let isError, let text, let error, let usage):
                            updateConversationID(sid)
                            recordUsage(usage)
                            finalResultSuccess = !isError
                            if !isError { finalResultResponse = text }
                            if isError { finalResultError = error }
                        }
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
                        onUpdate(.liveOutput(nil))
                        onUpdate(.textDelta(text))
                    case .toolActivity(let label, let log):
                        onUpdate(.activity(label))
                        recordActivityLog(log)
                    case .toolOutput(let output):
                        onUpdate(.liveOutput(output))
                    case .turnCompleted(let usage):
                        recordUsage(usage)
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
            let stdoutReader = StreamingPipeReader(
                pipe: stdoutPipe,
                label: "com.agentdouble.termia.chatable.stdout"
            ) { chunk in
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0a) {
                    let lineData = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    handleLine(lineData)
                }
            }

            process.waitUntilExit()
            handle.markFinished()
            stdoutReader.finish(timeout: 0.5)
            stderrReader.finish(timeout: 0.5)
            if !pending.isEmpty {
                handleLine(pending)
            }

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
                let finalPrompts = !capturedPrompts.isEmpty
                    ? capturedPrompts
                    : ChatableQuestionDetector.detectFallbackChoices(in: finalText)
                onComplete(.success(ChatableTurnResult(
                    conversationID: capturedConversationID,
                    responseText: finalText,
                    usage: capturedUsage,
                    promptChoices: finalPrompts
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

    func launch(process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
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

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Safe non-blocking pipe reader backed by `DispatchSourceRead` that closes its
/// owned FD exclusively inside the cancel handler, preventing `FileHandle.availableData`
/// crashes and infinite hangs when background descendants inherit stdout/stderr.
final class StreamingPipeReader: @unchecked Sendable {
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var finished = false
    private let fd: Int32

    init(
        pipe: Pipe,
        label: String,
        onChunk: @escaping (Data) -> Void
    ) {
        let rawFD = pipe.fileHandleForReading.fileDescriptor
        let ownedFD = dup(rawFD)
        try? pipe.fileHandleForReading.close()
        self.fd = ownedFD
        self.queue = DispatchQueue(label: label, qos: .utility)

        guard ownedFD >= 0 else {
            self.finished = true
            return
        }
        _ = fcntl(ownedFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(ownedFD, F_GETFL)
        if flags >= 0 {
            _ = fcntl(ownedFD, F_SETFL, flags | O_NONBLOCK)
        }

        let readSource = DispatchSource.makeReadSource(fileDescriptor: ownedFD, queue: queue)
        self.source = readSource
        group.enter()
        readSource.setEventHandler { [weak self] in
            self?.drain(onChunk: onChunk)
        }
        readSource.setCancelHandler { [weak self] in
            close(ownedFD)
            self?.markDone()
        }
        readSource.activate()
    }

    private func drain(onChunk: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                onChunk(Data(buffer[..<count]))
            } else if count == 0 {
                source?.cancel()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                source?.cancel()
                return
            }
        }
    }

    private func markDone() {
        lock.lock()
        let shouldLeave = !finished
        finished = true
        lock.unlock()
        if shouldLeave {
            group.leave()
        }
    }

    func finish(timeout: TimeInterval = 0.5) {
        guard fd >= 0 else { return }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            source?.cancel()
            _ = group.wait(timeout: .now() + 0.5)
        }
    }
}

import AppUI
import RemoteSSH
import AgentsCore
import AppKit
import Darwin
import Foundation
import Network
import TerminalSession

public struct ChatableTurnRequest: Sendable {
    public let agent: SessionAgent
    public let prompt: String
    public let conversationID: String?
    public let directory: String
    public let connection: SSHConnection?
    public let imagePaths: [String]
    /// Local folders the agent may use besides `directory`.
    public let additionalDirectories: [String]
    public let model: String?
    public let effort: String?
    /// Existing detached remote run identifier to re-attach to (instead of starting a new run).
    public let runID: String?
    /// Byte offset in the remote `stdout.jsonl` stream already consumed before re-attaching.
    public let resumeOffset: Int64
    /// Assistant response text already accumulated prior to re-attaching after an app restart.
    public let initialResponseText: String
    /// Optional additional environment variables injected into local CLI runs (e.g. MimpliControl config, CTO tab ID).
    public let extraEnvironment: [String: String]

    public init(
        agent: SessionAgent,
        prompt: String,
        conversationID: String?,
        directory: String,
        connection: SSHConnection?,
        imagePaths: [String] = [],
        additionalDirectories: [String] = [],
        model: String? = nil,
        effort: String? = nil,
        runID: String? = nil,
        resumeOffset: Int64 = 0,
        initialResponseText: String = "",
        extraEnvironment: [String: String] = [:]
    ) {
        self.agent = agent
        self.prompt = prompt
        self.conversationID = conversationID
        self.directory = directory
        self.connection = connection
        self.imagePaths = imagePaths
        self.additionalDirectories = additionalDirectories
        self.model = model
        self.effort = effort
        self.runID = runID
        self.resumeOffset = max(0, resumeOffset)
        self.initialResponseText = initialResponseText
        self.extraEnvironment = extraEnvironment
    }
}

public struct ChatableTurnResult: Equatable, Sendable {
    public let conversationID: String?
    public let responseText: String
    public let usage: ChatableUsageSummary?
    public let promptChoices: [ChatableQuestionPrompt]

    public init(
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

public enum ChatableStreamUpdate: Equatable, Sendable {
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
    /// Model the agent says it is running.
    case model(String)
    /// Interactive choices emitted by `ask_question` / `AskUserQuestion`.
    case questionPrompts([ChatableQuestionPrompt])
    /// Detached remote run started on an SSH machine so the tab can persist its recovery reference.
    case remoteRunStarted(runID: String)
    /// Confirmed byte offset processed from a detached remote run's `stdout.jsonl`.
    case remoteRunProgress(runID: String, stdoutOffset: Int64)
}

public enum ChatableTurnOutcome: Equatable, Sendable {
    case success(ChatableTurnResult)
    case failure(String)
    case cancelled
}

public protocol ChatableTurnHandle: AnyObject {
    func cancel()
    /// Detaches the local viewer without killing a detached remote agent run (e.g. on app quit).
    func detach()
}

extension ChatableTurnHandle {
    public func detach() { cancel() }
}

public protocol ChatableAgentRunning: AnyObject {
    func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle
}

// MARK: - Rich AGY NDJSON Parser (Chatable)

/// Enriched NDJSON parser for `agy --output-format stream-json` that surfaces exact tool parameters
/// and live tool output while the agent is working.
public enum ChatableAgyStreamEvent: Equatable, Sendable {
    case initialized(conversationID: String?, model: String? = nil)
    case textDelta(String, conversationID: String?)
    case toolActive(label: String, conversationID: String?)
    case toolDone(label: String?, output: String?, conversationID: String?)
    case questionPrompts([ChatableQuestionPrompt], conversationID: String?)
    case usage(ChatableUsageSummary, conversationID: String?)
    case result(conversationID: String?, status: String, response: String?, error: String?, usage: ChatableUsageSummary?)

    public static func parse(line data: Data) -> ChatableAgyStreamEvent? {
        parseAll(line: data).first
    }

    public static func parseAll(line data: Data) -> [ChatableAgyStreamEvent] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = json["event"] as? String else {
            return []
        }

        switch event {
        case "init":
            let cid = cleaned((json["conversation_id"] as? String)
                ?? ((json["init"] as? [String: Any])?["conversation_id"] as? String))
            return [.initialized(conversationID: cid, model: cleaned((json["init"] as? [String: Any])?["model"] as? String))]

        case "step_update":
            guard let update = json["step_update"] as? [String: Any] else { return [] }
            let cid = cleaned(update["conversation_id"] as? String)
            let stepType = (update["step_type"] as? String ?? "").lowercased()
            let state = (update["state"] as? String ?? "").uppercased()

            if stepType == "agent_response" {
                var events: [ChatableAgyStreamEvent] = []
                if let delta = update["text_delta"] as? String, !delta.isEmpty {
                    events.append(.textDelta(delta, conversationID: cid))
                }
                if let parsedUsage = parseUsageDict(update["usage"] as? [String: Any]) {
                    events.append(.usage(parsedUsage, conversationID: cid))
                }
                return events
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
                        return [.questionPrompts(prompts, conversationID: cid)]
                    }
                }
                let label = describeTool(name: toolName, parameters: params)
                if state == "ACTIVE" {
                    return [.toolActive(label: label, conversationID: cid)]
                } else if state == "DONE" {
                    let output = previewOutput(info?["output"] as? String)
                    return [.toolDone(label: label, output: output, conversationID: cid)]
                }
            }
            if let parsedUsage = parseUsageDict(update["usage"] as? [String: Any]) {
                return [.usage(parsedUsage, conversationID: cid)]
            }
            return []

        case "result":
            guard let result = json["result"] as? [String: Any] else { return [] }
            let cid = cleaned((result["conversation_id"] as? String) ?? (json["conversation_id"] as? String))
            let status = (result["status"] as? String ?? "SUCCESS").uppercased()
            let response = result["response"] as? String
            let error = cleaned((result["error"] as? String) ?? (result["message"] as? String))
            let usage = parseUsageDict((result["usage"] as? [String: Any])
                ?? (result["stats"] as? [String: Any])
                ?? (json["usage"] as? [String: Any]),
                extraCost: (result["cost_usd"] as? Double) ?? (result["total_cost_usd"] as? Double))
            return [.result(conversationID: cid, status: status, response: response, error: error, usage: usage)]

        default:
            return []
        }
    }

    public static func parseUsageDict(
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

    public static func describeTool(name: String, parameters: [String: Any]?) -> String {
        let lower = name.lowercased()
        let pathParam = (parameters?["Path"] as? String)
            ?? (parameters?["path"] as? String)
            ?? (parameters?["AbsolutePath"] as? String)
            ?? (parameters?["TargetFile"] as? String)
            ?? (parameters?["DirectoryPath"] as? String)
            ?? (parameters?["SearchPath"] as? String)
        let basename = pathParam.map { RemotePath.lastComponent(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }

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

    public static func previewOutput(_ raw: String?) -> String? {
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
public enum ClaudeStreamEvent: Equatable, Sendable {
    case session(String)
    case model(String)
    case textDelta(String, sessionID: String?)
    case toolActivity(String?, log: String?, sessionID: String?)
    case toolOutput(String, sessionID: String?)
    case questionPrompts([ChatableQuestionPrompt], sessionID: String?)
    case assistantText(String, sessionID: String?, usage: ChatableUsageSummary?)
    case result(sessionID: String?, isError: Bool, text: String?, error: String?, usage: ChatableUsageSummary?)

    public static func parse(line data: Data) -> ClaudeStreamEvent? {
        parseAll(line: data).first
    }

    public static func parseAll(line data: Data) -> [ClaudeStreamEvent] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return []
        }

        let sid = cleaned(json["session_id"] as? String)

        switch type {
        case "system":
            let model = json["subtype"] as? String == "init" ? cleaned(json["model"] as? String) : nil
            return [sid.map(ClaudeStreamEvent.session), model.map(ClaudeStreamEvent.model)].compactMap { $0 }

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

            case "message_start":
                // A subagent may run another model than the worker itself.
                guard json["parent_tool_use_id"] as? String == nil,
                      let model = cleaned((event["message"] as? [String: Any])?["model"] as? String) else { return [] }
                return [.model(model)]

            default:
                return []
            }

        case "assistant":
            guard let message = json["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            let isSubagent = cleaned(json["parent_tool_use_id"] as? String) != nil
            let msgUsage = isSubagent ? nil : ChatableAgyStreamEvent.parseUsageDict(message["usage"] as? [String: Any])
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

    public static func describeTool(name: String, input: [String: Any]?) -> String {
        let lower = name.lowercased()
        let pathParam = (input?["file_path"] as? String)
            ?? (input?["path"] as? String)
            ?? (input?["notebook_path"] as? String)
        let basename = pathParam.map { RemotePath.lastComponent(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }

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
public enum CodexStreamEvent: Equatable, Sendable {
    case threadStarted(String)
    case text(String)
    case toolActivity(String?, log: String?)
    case toolOutput(String)
    case turnCompleted(usage: ChatableUsageSummary?)
    case turnFailed(String)
    case error(String)

    public static func parse(line data: Data) -> CodexStreamEvent? {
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
                let basename = firstPath.map { RemotePath.lastComponent(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }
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

// MARK: - AGY Stderr & Background-Task Transcript Recovery

/// Parses live status lines emitted by `agy --output-format stream-json` on stderr.
public enum ChatableAgyStderrEvent: Equatable, Sendable {
    /// Emitted when the root agent has finished replying (`PLANNER_RESPONSE`) but `agy` print mode
    /// keeps waiting because one or more background `run_command`/subagent steps are still `RUNNING`
    /// (which also holds back stdout emission of the already-written reply behind the running step).
    case waitingForBackgroundTasks(Int)

    public static func parse(line raw: String) -> ChatableAgyStderrEvent? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"root agent idle;\s*waiting for (\d+) background task\(s\) to finish"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
              match.numberOfRanges >= 2,
              let countRange = Range(match.range(at: 1), in: trimmed),
              let count = Int(trimmed[countRange]),
              count > 0 else {
            return nil
        }
        return .waitingForBackgroundTasks(count)
    }

    public var activityLabel: String {
        switch self {
        case .waitingForBackgroundTasks(let count):
            return count == 1
                ? "En attente d’une tâche en arrière-plan…"
                : "En attente de \(count) tâches en arrière-plan…"
        }
    }
}

/// Reads an already-completed `PLANNER_RESPONSE` from `agy`'s local `transcript.jsonl` when
/// `agy` print mode withholds stdout emission behind an earlier background step still in `RUNNING`.
public enum ChatableAgyTranscriptRecovery {
    public static func defaultBrainDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
    }

    public static func transcriptURL(
        forConversationID conversationID: String,
        brainDirectory: URL = defaultBrainDirectory()
    ) -> URL? {
        let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: trimmed) != nil else { return nil }
        return brainDirectory
            .appendingPathComponent(trimmed, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl", isDirectory: false)
    }

    /// Returns the next `step_index` boundary before launching a turn, so recovery only reads
    /// responses created during the current turn.
    public static func baselineStepIndex(
        forConversationID conversationID: String?,
        brainDirectory: URL = defaultBrainDirectory()
    ) -> Int {
        guard let conversationID,
              let url = transcriptURL(forConversationID: conversationID, brainDirectory: brainDirectory),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return 0
        }
        var maxStep = -1
        for line in text.components(separatedBy: .newlines) where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let stepIndex = obj["step_index"] as? Int else { continue }
            if stepIndex > maxStep { maxStep = stepIndex }
        }
        return maxStep + 1
    }

    /// Extracts the latest non-empty `PLANNER_RESPONSE` content with `step_index >= minStepIndex`.
    public static func latestPlannerResponse(
        forConversationID conversationID: String,
        minStepIndex: Int,
        brainDirectory: URL = defaultBrainDirectory()
    ) -> String? {
        guard let url = transcriptURL(forConversationID: conversationID, brainDirectory: brainDirectory),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        var latest: (stepIndex: Int, content: String)?
        for line in text.components(separatedBy: .newlines) where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  (obj["type"] as? String) == "PLANNER_RESPONSE",
                  let stepIndex = obj["step_index"] as? Int,
                  stepIndex >= minStepIndex,
                  let content = obj["content"] as? String else {
                continue
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if latest == nil || stepIndex >= latest!.stepIndex {
                latest = (stepIndex, content)
            }
        }
        return latest?.content
    }
}

// MARK: - Unified Local & SSH CLI Runner

/// Executes `agy`, `claude`, or `codex` in streaming NDJSON mode locally or over SSH.
/// Over SSH, each turn runs inside a detached remote worker (`setsid` on POSIX, WMI detached
/// PowerShell worker on Windows) writing `stdout.jsonl` so closing the Mac or dropping SSH
/// never kills the agent and automatically resumes streaming.
public final class ChatableCLIClient: ChatableAgentRunning {
    public struct RemoteRunDoneSentinel: Equatable, Sendable {
        public let exitCode: Int32
        public let stderr: String
        public let missing: Bool
    }

    public typealias SSHProcessFactory = @Sendable (SSHConnection, String) -> (executableURL: URL, arguments: [String])
    public typealias RemoteCancelExecutor = @Sendable (SSHConnection, String) -> Void

    private let resolveExecutable: @Sendable (SessionAgent) -> URL?
    private let baseEnvironment: @Sendable () -> [String: String]
    private let sshProcessFactory: SSHProcessFactory
    private let usesCustomSSHFactory: Bool
    private let remoteCancelExecutor: RemoteCancelExecutor
    private let reconnectDelays: [TimeInterval]
    private let agyBrainDirectory: URL
    private let codexHomeDirectory: URL?

    public init(
        resolveExecutable: @escaping @Sendable (SessionAgent) -> URL? = { agent in
            UsageCommand.executable(named: agent.rawValue)
        },
        baseEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        sshProcessFactory: SSHProcessFactory? = nil,
        remoteCancelExecutor: RemoteCancelExecutor? = nil,
        reconnectDelays: [TimeInterval] = [1, 2, 4, 8, 15],
        agyBrainDirectory: URL = ChatableAgyTranscriptRecovery.defaultBrainDirectory(),
        codexHomeDirectory: URL? = nil
    ) {
        self.resolveExecutable = resolveExecutable
        self.baseEnvironment = baseEnvironment
        self.usesCustomSSHFactory = sshProcessFactory != nil
        self.sshProcessFactory = sshProcessFactory ?? { connection, remoteCmd in
            (URL(fileURLWithPath: "/usr/bin/ssh"), connection.arguments(interactive: false) + [remoteCmd])
        }
        self.remoteCancelExecutor = remoteCancelExecutor ?? { connection, runID in
            DispatchQueue.global(qos: .utility).async {
                if RemoteExecution.isWindows(connection, detectIfNeeded: true) {
                    _ = try? RemoteExecution.runRaw(
                        connection,
                        command: WindowsRemoteAgentSupport.remoteCancelCommand(runID: runID),
                        timeout: 8
                    )
                } else {
                    _ = try? RemoteExecution.run(
                        connection,
                        command: ChatableCLIClient.remoteCancelCommand(runID: runID),
                        timeout: 8
                    )
                }
            }
        }
        self.reconnectDelays = reconnectDelays.isEmpty ? [1] : reconnectDelays
        self.agyBrainDirectory = agyBrainDirectory
        self.codexHomeDirectory = codexHomeDirectory
    }

    public static func enrichedEnvironment(
        from base: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: String] {
        var env = base
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let requiredPaths = [
            home.appendingPathComponent(".local/bin").path,
            home.appendingPathComponent(".opencode/bin").path,
            home.appendingPathComponent(".bun/bin").path,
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

    public static func promptWithImageContext(_ prompt: String, imagePaths: [String], agent: SessionAgent) -> String {
        let valid = imagePaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else { return prompt }
        let base = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrompt = base.isEmpty ? "Analyse l’image jointe." : base
        if agent == .codex || agent == .opencode || agent == .pi {
            return effectivePrompt
        }
        let list = valid.map { "- \($0)" }.joined(separator: "\n")
        return """
        [Image(s) jointe(s) par l’utilisateur — lis/inspecte ces fichiers directement :]
        \(list)

        \(effectivePrompt)
        """
    }

    public static func localArguments(for request: ChatableTurnRequest) -> (arguments: [String], stdinPrompt: String?) {
        let cid = request.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validCID = (cid?.isEmpty == false) ? cid : nil
        let validModel = request.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let validEffort = request.effort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let validImages = request.imagePaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let attachmentDirs = Array(Set(validImages.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().path
        })).sorted()
        let extraDirectories = attachmentDirs + request.additionalDirectories.filter { !attachmentDirs.contains($0) }
        let finalPrompt = promptWithImageContext(request.prompt, imagePaths: validImages, agent: request.agent)

        switch request.agent {
        case .agy:
            var args = ["--output-format", "stream-json"]
            if let validCID { args += ["--conversation", validCID] }
            if let validModel { args += ["--model", validModel] }
            if let validEffort { args += ["--effort", validEffort] }
            for dir in extraDirectories {
                args += ["--add-dir", dir]
            }
            args += ["-p", finalPrompt]
            return (args, nil)

        case .claude:
            var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages"]
            if let validCID { args += ["--resume", validCID] }
            if let validModel { args += ["--model", validModel] }
            if let validEffort { args += ["--effort", validEffort] }
            for dir in extraDirectories {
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

        case .opencode:
            var args = ["run", "--format", "json", "--auto"]
            if let validCID { args += ["--session", validCID] }
            if let validModel {
                let modelSpec = (validEffort != nil && !validModel.contains("#"))
                    ? "\(validModel)#\(validEffort!)"
                    : validModel
                args += ["--model", modelSpec]
            }
            for image in validImages {
                args += ["--file", image]
            }
            args += ["--", finalPrompt]
            return (args, nil)

        case .pi:
            var args = ["--mode", "json", "-p"]
            if let validCID { args += ["--session", validCID] }
            if let validModel { args += ["--model", validModel] }
            if let validEffort { args += ["--thinking", validEffort] }
            args.append("--")
            for image in validImages {
                args.append("@\(image)")
            }
            args.append(finalPrompt)
            return (args, nil)
        }
    }

    public static func parseRemoteRunStartedSentinel(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["__termia_remote_run_started__"] as? Bool) == true else {
            return false
        }
        return true
    }

    public static func parseRemoteRunDoneSentinel(_ data: Data) -> RemoteRunDoneSentinel? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["__termia_remote_run_done__"] as? Bool) == true else {
            return nil
        }
        let exitCode: Int32
        if let n = json["exit_code"] as? Int { exitCode = Int32(clamping: n) }
        else if let n = json["exit_code"] as? NSNumber { exitCode = n.int32Value }
        else { exitCode = 0 }
        let stderr = (json["stderr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let missing = (json["missing"] as? Bool) ?? false
        return RemoteRunDoneSentinel(exitCode: exitCode, stderr: stderr, missing: missing)
    }

    public static func remoteCancelCommand(runID: String) -> String {
        let cancelScript = """
        import json, os, re, signal, time, sys
        run_id = sys.argv[1]
        if not re.fullmatch(r"[a-z0-9-]+", run_id):
            raise SystemExit(0)
        run_dir = os.path.join(os.path.expanduser("~/.local/state/termish/chatable-runs"), run_id)
        meta_path = os.path.join(run_dir, "meta.json")
        done_path = os.path.join(run_dir, "done.json")
        if not os.path.isfile(meta_path):
            raise SystemExit(0)
        try:
            meta = json.load(open(meta_path, "r", encoding="utf-8"))
            pgid = int(meta.get("pgid") or 0)
            pid = int(meta.get("pid") or 0)
        except Exception:
            raise SystemExit(0)
        def kill_target(sig):
            if pgid > 1:
                try:
                    os.killpg(pgid, sig)
                    return
                except OSError:
                    pass
            if pid > 1:
                try:
                    os.kill(pid, sig)
                except OSError:
                    pass
        kill_target(signal.SIGTERM)
        deadline = time.time() + 1.0
        while time.time() < deadline and not os.path.isfile(done_path):
            if pid > 1:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                except OSError:
                    break
            time.sleep(0.05)
        if not os.path.isfile(done_path):
            kill_target(signal.SIGKILL)
            try:
                tmp = done_path + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump({"exit_code": 143, "cancelled": True, "finished_at": time.time()}, f)
                os.replace(tmp, done_path)
            except OSError:
                pass
        """
        return RemoteExecution.pathSetup + ShellQuote.command(["python3", "-c", cancelScript, runID])
    }

    /// Builds an idempotent detached runner & tail command executed over non-interactive SSH.
    /// Starting with a `runID` spawns a `setsid` worker writing to `stdout.jsonl` so SSH disconnects
    /// never kill the remote agent; re-invoking with the same `runID` and `offset` seamlessly resumes.
    public static func remoteCommand(
        for request: ChatableTurnRequest,
        remoteImagePaths: [String] = [],
        runID: String = UUID().uuidString.lowercased(),
        offset: Int64 = 0,
        attachOnly: Bool = false
    ) -> String {
        let cid = request.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effort = request.effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let imagesJSON = (try? String(data: JSONSerialization.data(withJSONObject: remoteImagePaths), encoding: .utf8)) ?? "[]"
        let mode = attachOnly ? "attach" : "start"
        let workerSource = """
        import json, os, signal, subprocess, sys, time
        run_dir = sys.argv[1]
        cfg = json.load(open(os.path.join(run_dir, "config.json"), "r", encoding="utf-8"))
        prompt = open(os.path.join(run_dir, "prompt.txt"), "r", encoding="utf-8").read()
        agent, exe, target = cfg["agent"], cfg["exe"], cfg["target"]
        cid, images, add_dirs = cfg["cid"], cfg["images"], cfg["add_dirs"]
        model, effort = cfg["model"], cfg["effort"]
        os.chdir(target)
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
            use_stdin = False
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
            use_stdin = False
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
            use_stdin = True
        elif agent == "opencode":
            argv = [exe, "run", "--format", "json", "--auto"]
            if cid:
                argv += ["--session", cid]
            if model:
                model_spec = f"{model}#{effort}" if (effort and "#" not in model) else model
                argv += ["--model", model_spec]
            for img in images:
                argv += ["--file", img]
            argv += ["--", prompt]
            use_stdin = False
        elif agent == "pi":
            argv = [exe, "--mode", "json", "-p"]
            if cid:
                argv += ["--session", cid]
            if model:
                argv += ["--model", model]
            if effort:
                argv += ["--thinking", effort]
            argv.append("--")
            for img in images:
                argv.append("@" + img)
            argv.append(prompt)
            use_stdin = False
        else:
            raise SystemExit(2)

        out_f = open(os.path.join(run_dir, "stdout.jsonl"), "ab", buffering=0)
        err_f = open(os.path.join(run_dir, "stderr.log"), "ab", buffering=0)
        proc = None

        def write_done(rc, cancelled=False):
            tmp = os.path.join(run_dir, "done.json.tmp")
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump({"exit_code": int(rc), "cancelled": bool(cancelled), "finished_at": time.time()}, f)
            os.replace(tmp, os.path.join(run_dir, "done.json"))

        def on_term(_signum, _frame):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            write_done(143, cancelled=True)
            if proc is not None and proc.poll() is None:
                try:
                    os.killpg(os.getpgrp(), signal.SIGTERM)
                except OSError:
                    try:
                        proc.terminate()
                    except OSError:
                        pass
            os._exit(143)

        signal.signal(signal.SIGTERM, on_term)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        try:
            if use_stdin:
                proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=out_f, stderr=err_f)
            else:
                proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=out_f, stderr=err_f)
            meta_tmp = os.path.join(run_dir, "meta.json.tmp")
            with open(meta_tmp, "w", encoding="utf-8") as f:
                json.dump({"pid": os.getpid(), "child_pid": proc.pid, "pgid": os.getpgrp(), "started_at": time.time()}, f)
            os.replace(meta_tmp, os.path.join(run_dir, "meta.json"))
            if use_stdin and proc.stdin is not None:
                proc.stdin.write(prompt.encode("utf-8"))
                proc.stdin.close()
            rc = proc.wait()
            write_done(rc)
        except Exception as exc:
            err_f.write((str(exc) + "\\n").encode("utf-8"))
            write_done(1)
        finally:
            out_f.close()
            err_f.close()
        """
        let workerEncoded = Data(workerSource.utf8).base64EncodedString()
        let pythonLauncher = """
        import base64, json, os, re, shutil, subprocess, sys, time
        agent, directory, cid, images_json, model, effort, run_id, offset_raw, mode, worker_b64 = sys.argv[1:11]
        if not re.fullmatch(r"[a-z0-9-]+", run_id):
            sys.stderr.write("Identifiant de session distante invalide.\\n")
            raise SystemExit(2)
        offset = max(0, int(offset_raw))
        attach_only = (mode == "attach")
        runs_root = os.path.expanduser("~/.local/state/termish/chatable-runs")
        os.makedirs(runs_root, mode=0o700, exist_ok=True)
        run_dir = os.path.join(runs_root, run_id)

        if not attach_only:
            cutoff = time.time() - 86400
            try:
                for entry in os.scandir(runs_root):
                    if entry.name == run_id or not entry.is_dir():
                        continue
                    done_marker = os.path.join(entry.path, "done.json")
                    if os.path.isfile(done_marker) and os.path.getmtime(done_marker) < cutoff:
                        shutil.rmtree(entry.path, ignore_errors=True)
            except OSError:
                pass

        meta_path = os.path.join(run_dir, "meta.json")
        done_path = os.path.join(run_dir, "done.json")
        stdout_path = os.path.join(run_dir, "stdout.jsonl")
        stderr_path = os.path.join(run_dir, "stderr.log")
        prompt_path = os.path.join(run_dir, "prompt.txt")
        lock_path = os.path.join(run_dir, "started.lock")
        worker_path = os.path.join(run_dir, "worker.py")

        def read_stderr_tail():
            try:
                with open(stderr_path, "rb") as f:
                    f.seek(0, os.SEEK_END)
                    size = f.tell()
                    f.seek(max(0, size - 16384))
                    return f.read().decode("utf-8", errors="replace").strip()
            except OSError:
                return ""

        def emit_done(exit_code, stderr_text="", missing=False):
            payload = {
                "__termia_remote_run_done__": True,
                "exit_code": int(exit_code),
                "stderr": stderr_text,
                "missing": bool(missing),
            }
            sys.stdout.buffer.write((json.dumps(payload) + "\\n").encode("utf-8"))
            sys.stdout.buffer.flush()

        if attach_only:
            if not os.path.isdir(run_dir):
                emit_done(1, "La session distante n’existe plus sur cette machine.", missing=True)
                raise SystemExit(0)
        else:
            os.makedirs(run_dir, mode=0o700, exist_ok=True)
            created = False
            try:
                fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                os.close(fd)
                created = True
            except FileExistsError:
                created = False

            if created:
                prompt = sys.stdin.read()
                target = os.path.expanduser(directory)
                if not os.path.isdir(target):
                    shutil.rmtree(run_dir, ignore_errors=True)
                    sys.stderr.write(f"Dossier introuvable : {target}\\n")
                    raise SystemExit(1)
                exe = shutil.which(agent)
                if not exe:
                    shutil.rmtree(run_dir, ignore_errors=True)
                    sys.stderr.write(f"La commande `{agent}` est introuvable sur cette machine.\\n")
                    raise SystemExit(127)
                images = [p for p in json.loads(images_json) if p]
                add_dirs = sorted({os.path.dirname(p) for p in images if os.path.dirname(p)})
                with open(prompt_path, "wb") as f:
                    f.write(prompt.encode("utf-8"))
                os.chmod(prompt_path, 0o600)
                open(stdout_path, "ab").close()
                open(stderr_path, "ab").close()
                config = {
                    "agent": agent,
                    "exe": exe,
                    "target": target,
                    "cid": cid,
                    "images": images,
                    "add_dirs": add_dirs,
                    "model": model,
                    "effort": effort,
                }
                config_path = os.path.join(run_dir, "config.json")
                with open(config_path, "w", encoding="utf-8") as f:
                    json.dump(config, f)
                os.chmod(config_path, 0o600)
                with open(worker_path, "wb") as f:
                    f.write(base64.b64decode(worker_b64))
                os.chmod(worker_path, 0o700)
                subprocess.Popen(
                    [sys.executable, worker_path, run_dir],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                    close_fds=True,
                )
                deadline = time.time() + 5.0
                while time.time() < deadline and not os.path.isfile(meta_path) and not os.path.isfile(done_path):
                    time.sleep(0.02)

        wait_deadline = time.time() + 5.0
        while not os.path.isfile(stdout_path) and not os.path.isfile(done_path) and time.time() < wait_deadline:
            time.sleep(0.02)

        fd = os.open(stdout_path, os.O_RDONLY) if os.path.isfile(stdout_path) else -1
        buf = b""
        pos = offset
        last_alive_check = time.time()

        def drain(final=False):
            global fd, buf, pos
            if fd < 0 and os.path.isfile(stdout_path):
                fd = os.open(stdout_path, os.O_RDONLY)
            if fd >= 0:
                while True:
                    chunk = os.pread(fd, 65536, pos)
                    if not chunk:
                        break
                    pos += len(chunk)
                    buf += chunk
                    while b"\\n" in buf:
                        line, buf = buf.split(b"\\n", 1)
                        sys.stdout.buffer.write(line + b"\\n")
                        sys.stdout.buffer.flush()
            if final and buf:
                sys.stdout.buffer.write(buf + b"\\n")
                sys.stdout.buffer.flush()
                buf = b""

        try:
            while True:
                drain(final=False)
                if os.path.isfile(done_path):
                    drain(final=True)
                    try:
                        done_info = json.load(open(done_path, "r", encoding="utf-8"))
                        rc = done_info.get("exit_code", 0)
                    except Exception:
                        rc = 0
                    emit_done(rc, read_stderr_tail())
                    raise SystemExit(0)
                now = time.time()
                if now - last_alive_check >= 1.0:
                    last_alive_check = now
                    if os.path.isfile(meta_path):
                        try:
                            pid = int(json.load(open(meta_path, "r", encoding="utf-8")).get("pid", 0))
                            if pid > 1:
                                os.kill(pid, 0)
                        except ProcessLookupError:
                            time.sleep(0.1)
                            if not os.path.isfile(done_path):
                                drain(final=True)
                                emit_done(1, read_stderr_tail() or "Le processus distant s’est arrêté de façon inattendue.")
                                raise SystemExit(0)
                        except (PermissionError, ValueError, OSError):
                            pass
                time.sleep(0.05)
        except BrokenPipeError:
            raise SystemExit(0)
        finally:
            if fd >= 0:
                os.close(fd)
        """
        let envPrefix = RemoteExecution.pathSetup
            + "export AGY_CLI_DISABLE_AUTO_UPDATE=true AGY_CLI_FORCE_FILE_TOKEN_STORAGE=\"${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-1}\"; "
        return envPrefix + ShellQuote.command([
            "python3", "-c", pythonLauncher,
            request.agent.rawValue, request.directory, cid, imagesJSON, model, effort,
            runID, String(max(0, offset)), mode, workerEncoded,
        ])
    }

    private static func uploadRemoteImages(
        _ localPaths: [String],
        to connection: SSHConnection,
        isWindows: Bool = false,
        isCancelled: () -> Bool = { false }
    ) throws -> [String] {
        var uploaded: [String] = []
        for path in localPaths {
            if isCancelled() { return uploaded }
            let url = URL(fileURLWithPath: path)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
            let remoteFilename = "\(UUID().uuidString.lowercased()).\(ext)"
            let out: Data
            if isWindows {
                out = try RemoteExecution.runRaw(
                    connection,
                    command: WindowsRemoteAgentSupport.uploadImageCommand(filename: remoteFilename),
                    timeout: 30,
                    input: data
                )
            } else {
                let uploadScript = """
                import os, sys
                root = os.path.expanduser("~/.local/state/termish/chatable-attachments")
                os.makedirs(root, mode=0o700, exist_ok=True)
                dest = os.path.join(root, sys.argv[1])
                with open(dest, "wb") as f:
                    f.write(sys.stdin.buffer.read())
                print(dest)
                """
                out = try RemoteExecution.run(
                    connection,
                    command: ShellQuote.command(["python3", "-c", uploadScript, remoteFilename]),
                    timeout: 30,
                    input: data
                )
            }
            let remotePath = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remotePath.isEmpty {
                uploaded.append(remotePath)
            }
        }
        return uploaded
    }

    public func runTurn(
        _ request: ChatableTurnRequest,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) -> ChatableTurnHandle {
        let handle = ChatableProcessTurnHandle()
        let executableResolver = resolveExecutable
        let envProvider = baseEnvironment
        let sshFactory = sshProcessFactory
        let customSSH = usesCustomSSHFactory
        let cancelRemote = remoteCancelExecutor
        let backoffDelays = reconnectDelays
        let brainDir = agyBrainDirectory
        let codexHome = codexHomeDirectory

        DispatchQueue.global(qos: .userInitiated).async {
            let accumulator = ChatableStreamAccumulator(
                agent: request.agent,
                initialConversationID: request.conversationID,
                initialText: request.initialResponseText,
                onUpdate: onUpdate
            )

            if let connection = request.connection {
                Self.runRemoteTurn(
                    request: request,
                    connection: connection,
                    handle: handle,
                    accumulator: accumulator,
                    sshFactory: sshFactory,
                    usesCustomSSHFactory: customSSH,
                    cancelRemote: cancelRemote,
                    reconnectDelays: backoffDelays,
                    onUpdate: onUpdate,
                    onComplete: onComplete
                )
                return
            }

            Self.runLocalTurn(
                request: request,
                handle: handle,
                accumulator: accumulator,
                executableResolver: executableResolver,
                envProvider: envProvider,
                agyBrainDirectory: brainDir,
                codexHomeDirectory: codexHome,
                onUpdate: onUpdate,
                onComplete: onComplete
            )
        }

        return handle
    }

    private static func runLocalTurn(
        request: ChatableTurnRequest,
        handle: ChatableProcessTurnHandle,
        accumulator: ChatableStreamAccumulator,
        executableResolver: @Sendable (SessionAgent) -> URL?,
        envProvider: @Sendable () -> [String: String],
        agyBrainDirectory: URL,
        codexHomeDirectory: URL?,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) {
        defer { handle.markFinished() }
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
        let baselineStepIndex = request.agent == .agy
            ? ChatableAgyTranscriptRecovery.baselineStepIndex(
                forConversationID: request.conversationID,
                brainDirectory: agyBrainDirectory
            )
            : 0
        let built = Self.localArguments(for: request)
        let process = Process()
        process.executableURL = executable
        process.arguments = built.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: expandedDir)
        var mergedEnv = Self.enrichedEnvironment(from: envProvider())
        for (key, value) in request.extraEnvironment {
            if key == "PATH" {
                let current = mergedEnv["PATH"] ?? ""
                mergedEnv["PATH"] = current.isEmpty ? value : "\(value):\(current)"
            } else {
                mergedEnv[key] = value
            }
        }
        process.environment = mergedEnv
        let stdinDataToWrite = built.stdinPrompt.map { Data($0.utf8) }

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
        var pendingStderr = Data()
        let isAgy = request.agent == .agy
        let handleStderrLine: @Sendable (Data) -> Void = { lineData in
            guard isAgy,
                  let text = String(data: lineData, encoding: .utf8),
                  let event = ChatableAgyStderrEvent.parse(line: text) else { return }
            onUpdate(.activity(event.activityLabel))
            // `agy` print mode withholds stdout emission of a completed PLANNER_RESPONSE
            // while an earlier background `run_command` step is still RUNNING. Recover the
            // reply directly from the local transcript so the user sees it immediately and
            // does not lose it if they stop or run `/new`.
            DispatchQueue.global(qos: .utility).async {
                for attempt in 0..<4 {
                    if handle.isCancelled { return }
                    if let cid = accumulator.currentConversationID,
                       let recovered = ChatableAgyTranscriptRecovery.latestPlannerResponse(
                           forConversationID: cid,
                           minStepIndex: baselineStepIndex,
                           brainDirectory: agyBrainDirectory
                       ) {
                        accumulator.applyTranscriptFallback(recovered)
                        onUpdate(.activity(event.activityLabel))
                        return
                    }
                    if attempt < 3 {
                        Thread.sleep(forTimeInterval: 0.15)
                    }
                }
            }
        }
        let stderrReader = StreamingPipeReader(
            pipe: stderrPipe,
            label: "com.agentdouble.termia.chatable.stderr"
        ) { chunk in
            stderrCollector.append(chunk)
            guard isAgy else { return }
            pendingStderr.append(chunk)
            while let newline = pendingStderr.firstIndex(of: 0x0a) {
                let lineData = Data(pendingStderr[..<newline])
                pendingStderr.removeSubrange(...newline)
                handleStderrLine(lineData)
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
                accumulator.handleLine(lineData)
            }
        }

        process.waitUntilExit()
        handle.clearProcess()
        stdoutReader.finish(timeout: 2.0)
        stderrReader.finish(timeout: 2.0)
        if !pending.isEmpty {
            accumulator.handleLine(pending)
        }
        if isAgy && !pendingStderr.isEmpty {
            handleStderrLine(pendingStderr)
        }

        if handle.isCancelled {
            onComplete(.cancelled)
            return
        }

        let stderrText = stderrCollector.text().trimmingCharacters(in: .whitespacesAndNewlines)
        var outcome = accumulator.finish(exitCode: process.terminationStatus, stderrText: stderrText)
        if request.agent == .codex,
           case .success(let result) = outcome,
           let threadID = result.conversationID,
           let exactUsage = CodexSessionUsageReader.latestContextUsage(
               threadID: threadID,
               codexHome: codexHomeDirectory
           ) {
            let refined = result.usage.map { exactUsage.mergingMetadata(from: $0) } ?? exactUsage
            onUpdate(.usage(refined))
            outcome = .success(ChatableTurnResult(
                conversationID: result.conversationID,
                responseText: result.responseText,
                usage: refined,
                promptChoices: result.promptChoices
            ))
        }
        onComplete(outcome)
    }

    private static func runRemoteTurn(
        request: ChatableTurnRequest,
        connection: SSHConnection,
        handle: ChatableProcessTurnHandle,
        accumulator: ChatableStreamAccumulator,
        sshFactory: SSHProcessFactory,
        usesCustomSSHFactory: Bool,
        cancelRemote: @escaping RemoteCancelExecutor,
        reconnectDelays: [TimeInterval],
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void,
        onComplete: @escaping @Sendable (ChatableTurnOutcome) -> Void
    ) {
        let waiter = ChatableReconnectWaiter()
        handle.setWakeup { waiter.wake() }
        defer {
            waiter.stop()
            handle.markFinished()
        }

        if handle.isCancelled {
            onComplete(.cancelled)
            return
        }

        let valid: SSHConnection
        do {
            valid = try connection.validated()
        } catch {
            onComplete(.failure("Connexion SSH invalide : \(error.localizedDescription)"))
            return
        }

        let isWindows = RemoteExecution.isWindows(
            valid,
            directory: request.directory,
            detectIfNeeded: !usesCustomSSHFactory
        )
        if isWindows && !usesCustomSSHFactory {
            RemoteExecution.cachePlatform(.windows, for: valid)
        }

        let requestedRunID = request.runID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isResumingExisting = (requestedRunID?.isEmpty == false)
        let runID = isResumingExisting ? requestedRunID! : UUID().uuidString.lowercased()

        let remoteImages: [String]
        let remotePromptData: Data?
        if isResumingExisting {
            remoteImages = []
            remotePromptData = nil
        } else {
            do {
                if !request.imagePaths.isEmpty {
                    onUpdate(.activity("Envoi de l’image…"))
                    remoteImages = try Self.uploadRemoteImages(
                        request.imagePaths,
                        to: valid,
                        isWindows: isWindows,
                        isCancelled: { handle.isCancelled }
                    )
                    onUpdate(.activity(nil))
                    if handle.isCancelled {
                        onComplete(.cancelled)
                        return
                    }
                } else {
                    remoteImages = []
                }
            } catch {
                if handle.isCancelled {
                    onComplete(.cancelled)
                    return
                }
                onComplete(.failure("Envoi d’image impossible : \(error.localizedDescription)"))
                return
            }
            let remotePrompt = Self.promptWithImageContext(request.prompt, imagePaths: remoteImages, agent: request.agent)
            remotePromptData = isWindows
                ? WindowsRemoteAgentSupport.remoteRunStdinData(
                    for: request,
                    remoteImagePaths: remoteImages,
                    prompt: remotePrompt
                )
                : Data(remotePrompt.utf8)
        }

        onUpdate(.remoteRunStarted(runID: runID))
        handle.setRemoteCancelHandler {
            cancelRemote(valid, runID)
        }

        var confirmedOffset: Int64 = request.resumeOffset
        var remoteStarted = isResumingExisting
        var reconnectAttempt = 0
        var showingReconnectActivity = false

        while true {
            if handle.isCancelled {
                onComplete(.cancelled)
                return
            }

            let attachOnly = isResumingExisting || remoteStarted
            let remoteCmd = isWindows
                ? WindowsRemoteAgentSupport.remoteRunCommand(
                    for: request,
                    remoteImagePaths: remoteImages,
                    runID: runID,
                    offset: confirmedOffset,
                    attachOnly: attachOnly
                )
                : Self.remoteCommand(
                    for: request,
                    remoteImagePaths: remoteImages,
                    runID: runID,
                    offset: confirmedOffset,
                    attachOnly: attachOnly
                )
            let launchSpec = sshFactory(valid, remoteCmd)
            let process = Process()
            process.executableURL = launchSpec.executableURL
            process.arguments = launchSpec.arguments
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

            let stdinDataToWrite = attachOnly ? nil : remotePromptData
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

            let attemptStartedAt = Date()
            let offsetBeforeAttempt = confirmedOffset

            do {
                guard try handle.launch(process: process) else {
                    onComplete(.cancelled)
                    return
                }
            } catch {
                onComplete(.failure("Impossible de lancer SSH : \(error.localizedDescription)"))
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
                label: "com.agentdouble.termia.chatable.remote.stderr"
            ) { chunk in
                stderrCollector.append(chunk)
            }

            var pending = Data()
            var doneSentinel: RemoteRunDoneSentinel?
            var sawAttemptReady = false
            let stdoutReader = StreamingPipeReader(
                pipe: stdoutPipe,
                label: "com.agentdouble.termia.chatable.remote.stdout"
            ) { chunk in
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0a) {
                    let lineData = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    if Self.parseRemoteRunStartedSentinel(lineData) {
                        remoteStarted = true
                        sawAttemptReady = true
                        if showingReconnectActivity {
                            showingReconnectActivity = false
                            onUpdate(.activity(nil))
                        }
                        continue
                    }
                    if let sentinel = Self.parseRemoteRunDoneSentinel(lineData) {
                        doneSentinel = sentinel
                        continue
                    }
                    confirmedOffset += Int64(lineData.count + 1)
                    remoteStarted = true
                    sawAttemptReady = true
                    if showingReconnectActivity {
                        showingReconnectActivity = false
                        onUpdate(.activity(nil))
                    }
                    accumulator.handleLine(lineData)
                    onUpdate(.remoteRunProgress(runID: runID, stdoutOffset: confirmedOffset))
                }
            }

            process.waitUntilExit()
            handle.clearProcess()
            stdoutReader.finish(timeout: 2.0)
            stderrReader.finish(timeout: 2.0)

            if handle.isCancelled {
                onComplete(.cancelled)
                return
            }

            if let sentinel = doneSentinel {
                onComplete(accumulator.finish(exitCode: sentinel.exitCode, stderrText: sentinel.stderr))
                return
            }

            let rawSSHStderr = stderrCollector.text().trimmingCharacters(in: .whitespacesAndNewlines)
            let sshStderr = isWindows ? WindowsRemoteShell.cleanStderr(rawSSHStderr) : rawSSHStderr
            if RemoteReconnectPolicy.isPermanentFailureMessage(sshStderr) {
                onComplete(.failure(sshStderr))
                return
            }
            if !attachOnly,
               !remoteStarted,
               (process.terminationStatus == 1 || process.terminationStatus == 2 || process.terminationStatus == 126 || process.terminationStatus == 127),
               !sshStderr.isEmpty {
                onComplete(.failure(sshStderr))
                return
            }

            // SSH dropped while the detached remote worker is still running on the remote host.
            // Reconnect seamlessly from `confirmedOffset` without losing output or cancelling the agent.
            if sawAttemptReady || confirmedOffset > offsetBeforeAttempt || Date().timeIntervalSince(attemptStartedAt) >= 5 {
                reconnectAttempt = 0
            }
            let delay = reconnectDelays[min(reconnectAttempt, reconnectDelays.count - 1)]
            reconnectAttempt += 1
            showingReconnectActivity = true
            onUpdate(.activity("Connexion coupée — l’agent continue sur \(valid.name), reconnexion…"))
            waiter.wait(timeout: delay, shouldStop: { handle.isCancelled })
        }
    }
}

private final class ChatableStreamAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let agent: SessionAgent
    private let onUpdate: @Sendable (ChatableStreamUpdate) -> Void

    private var capturedConversationID: String?
    private var accumulatedText: String
    private var pendingTranscriptFallbackEcho = ""
    private var finalResultSuccess: Bool?
    private var finalResultResponse: String?
    private var finalResultError: String?
    private var capturedUsage: ChatableUsageSummary?
    private var sawStepUsageInTurn = false
    private var capturedPrompts: [ChatableQuestionPrompt] = []
    private var claudeStreamedAnyDelta = false
    private var piStreamedAnyDelta = false
    private var sawToolSinceLastText = false
    private var lastLoggedActivity: String?
    private var reportedModel: String?

    init(
        agent: SessionAgent,
        initialConversationID: String?,
        initialText: String,
        onUpdate: @escaping @Sendable (ChatableStreamUpdate) -> Void
    ) {
        self.agent = agent
        self.capturedConversationID = initialConversationID
        self.accumulatedText = initialText
        self.onUpdate = onUpdate
    }

    var currentConversationID: String? {
        lock.lock()
        defer { lock.unlock() }
        return capturedConversationID
    }

    /// Surfaces a reply recovered from `agy`'s local `transcript.jsonl` while `agy` print mode
    /// withholds stdout behind an active background task, and remembers it to deduplicate if `agy`
    /// later emits the same text on stdout once the background task finishes.
    func applyTranscriptFallback(_ recovered: String) {
        let trimmed = recovered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let updates: [ChatableStreamUpdate] = lock.withLock {
            guard accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return []
            }
            accumulatedText = recovered
            pendingTranscriptFallbackEcho = recovered
            sawToolSinceLastText = true
            return [.liveOutput(nil), .textDelta(recovered)]
        }
        for u in updates { onUpdate(u) }
    }

    private func consumeFallbackEcho(from delta: String) -> String {
        guard !pendingTranscriptFallbackEcho.isEmpty else { return delta }
        var remainingDelta = delta
        while !pendingTranscriptFallbackEcho.isEmpty && !remainingDelta.isEmpty {
            if remainingDelta.first == pendingTranscriptFallbackEcho.first {
                remainingDelta.removeFirst()
                pendingTranscriptFallbackEcho.removeFirst()
            } else {
                // Diverged from fallback text; stop suppressing.
                pendingTranscriptFallbackEcho = ""
                break
            }
        }
        if pendingTranscriptFallbackEcho.isEmpty && remainingDelta == "\n" {
            // `agy` appends a trailing newline to its delayed `PLANNER_RESPONSE` step_update.
            return ""
        }
        return remainingDelta
    }

    private func updateConversationIDLocked(_ cid: String?, out: inout [ChatableStreamUpdate]) {
        guard let cid, !cid.isEmpty, capturedConversationID != cid else { return }
        capturedConversationID = cid
        out.append(.conversationID(cid))
    }

    private func recordModelLocked(_ model: String?, out: inout [ChatableStreamUpdate]) {
        guard let model, model != "<synthetic>", model != reportedModel else { return }
        // Claude announces `claude-opus-5-6[1m]`, then answers as `claude-opus-5-6`.
        if let reportedModel, reportedModel.hasPrefix("\(model)[") { return }
        reportedModel = model
        out.append(.model(model))
    }

    private func recordUsageLocked(_ next: ChatableUsageSummary?, out: inout [ChatableStreamUpdate]) {
        guard let next, next.hasData else { return }
        capturedUsage = capturedUsage?.merged(with: next) ?? next
        if let merged = capturedUsage {
            out.append(.usage(merged))
        }
    }

    private func recordStepUsageLocked(_ next: ChatableUsageSummary?, out: inout [ChatableStreamUpdate]) {
        guard let next, next.hasData else { return }
        sawStepUsageInTurn = true
        recordUsageLocked(next, out: &out)
    }

    /// `agy` and `claude` emit cumulative usage on `result` (summed across multiple steps/turns),
    /// while per-step events (`step_update` / top-level `assistant`) carry the exact single-call context load.
    private func recordResultUsageLocked(_ next: ChatableUsageSummary?, out: inout [ChatableStreamUpdate]) {
        guard let next, next.hasData else { return }
        if sawStepUsageInTurn, let existing = capturedUsage {
            let merged = existing.mergingMetadata(from: next)
            capturedUsage = merged
            out.append(.usage(merged))
        } else {
            recordUsageLocked(next, out: &out)
        }
    }

    private func recordActivityLogLocked(_ label: String?, out: inout [ChatableStreamUpdate]) {
        guard let label, !label.isEmpty, label != lastLoggedActivity else { return }
        lastLoggedActivity = label
        out.append(.activityLog(label))
    }

    private func appendStreamedDeltaLocked(_ rawDelta: String, out: inout [ChatableStreamUpdate]) {
        let delta = consumeFallbackEcho(from: rawDelta)
        guard !delta.isEmpty else { return }
        if sawToolSinceLastText && !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") && !delta.hasPrefix("\n") {
            accumulatedText.append("\n\n")
            out.append(.textDelta("\n\n"))
        }
        sawToolSinceLastText = false
        accumulatedText.append(delta)
        out.append(.activity(nil))
        out.append(.liveOutput(nil))
        out.append(.textDelta(delta))
    }

    func handleLine(_ lineData: Data) {
        let updates: [ChatableStreamUpdate] = lock.withLock {
            var out: [ChatableStreamUpdate] = []
            switch agent {
            case .agy:
                let events = ChatableAgyStreamEvent.parseAll(line: lineData)
                for parsed in events {
                    switch parsed {
                    case .initialized(let cid, let model):
                        updateConversationIDLocked(cid, out: &out)
                        recordModelLocked(model, out: &out)
                    case .textDelta(let delta, let cid):
                        updateConversationIDLocked(cid, out: &out)
                        appendStreamedDeltaLocked(delta, out: &out)
                    case .toolActive(let label, let cid):
                        updateConversationIDLocked(cid, out: &out)
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.activity(label))
                    case .toolDone(let label, let output, let cid):
                        updateConversationIDLocked(cid, out: &out)
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        if let output, !output.isEmpty {
                            out.append(.activity(label))
                            out.append(.liveOutput(output))
                        } else {
                            out.append(.activity(nil))
                        }
                    case .questionPrompts(let prompts, let cid):
                        updateConversationIDLocked(cid, out: &out)
                        capturedPrompts = prompts
                        out.append(.questionPrompts(prompts))
                    case .usage(let usage, let cid):
                        updateConversationIDLocked(cid, out: &out)
                        recordStepUsageLocked(usage, out: &out)
                    case .result(let cid, let status, let response, let error, let usage):
                        updateConversationIDLocked(cid, out: &out)
                        recordResultUsageLocked(usage, out: &out)
                        finalResultSuccess = (status == "SUCCESS")
                        finalResultResponse = response
                        finalResultError = error
                    }
                }

            case .claude:
                let events = ClaudeStreamEvent.parseAll(line: lineData)
                for parsed in events {
                    switch parsed {
                    case .session(let sid):
                        updateConversationIDLocked(sid, out: &out)
                    case .model(let model):
                        recordModelLocked(model, out: &out)
                    case .textDelta(let delta, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        claudeStreamedAnyDelta = true
                        appendStreamedDeltaLocked(delta, out: &out)
                    case .toolActivity(let label, let log, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        if label != nil, !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.activity(label))
                        recordActivityLogLocked(log, out: &out)
                    case .toolOutput(let output, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.liveOutput(output))
                    case .questionPrompts(let prompts, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        capturedPrompts = prompts
                        out.append(.questionPrompts(prompts))
                    case .assistantText(let text, let sid, let usage):
                        updateConversationIDLocked(sid, out: &out)
                        recordStepUsageLocked(usage, out: &out)
                        if !claudeStreamedAnyDelta && !text.isEmpty {
                            if !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") {
                                accumulatedText.append("\n\n")
                                out.append(.textDelta("\n\n"))
                            }
                            sawToolSinceLastText = false
                            accumulatedText.append(text)
                            out.append(.textDelta(text))
                        }
                    case .result(let sid, let isError, let text, let error, let usage):
                        updateConversationIDLocked(sid, out: &out)
                        recordResultUsageLocked(usage, out: &out)
                        finalResultSuccess = !isError
                        if !isError { finalResultResponse = text }
                        if isError { finalResultError = error }
                    }
                }

            case .codex:
                guard let parsed = CodexStreamEvent.parse(line: lineData) else { return [] }
                switch parsed {
                case .threadStarted(let tid):
                    updateConversationIDLocked(tid, out: &out)
                case .text(let text):
                    if !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") {
                        accumulatedText.append("\n\n")
                        out.append(.textDelta("\n\n"))
                    }
                    accumulatedText.append(text)
                    out.append(.activity(nil))
                    out.append(.liveOutput(nil))
                    out.append(.textDelta(text))
                case .toolActivity(let label, let log):
                    out.append(.activity(label))
                    recordActivityLogLocked(log, out: &out)
                case .toolOutput(let output):
                    out.append(.liveOutput(output))
                case .turnCompleted(let usage):
                    // Codex sums this over the whole thread: it only travels with the result, which the exact
                    // rollout reading replaces, so the context gauge never flashes the cumulative figure.
                    if let usage, usage.hasData { capturedUsage = usage }
                    finalResultSuccess = true
                case .turnFailed(let msg):
                    finalResultSuccess = false
                    finalResultError = msg
                case .error(let msg):
                    if finalResultError == nil {
                        finalResultError = msg
                    }
                }

            case .opencode:
                let events = OpenCodeStreamEvent.parseAll(line: lineData)
                for parsed in events {
                    switch parsed {
                    case .session(let sid):
                        updateConversationIDLocked(sid, out: &out)
                    case .model(let model):
                        recordModelLocked(model, out: &out)
                    case .text(let text, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        appendStreamedDeltaLocked(text, out: &out)
                    case .toolActivity(let label, let log, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        if label != nil, !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.activity(label))
                        recordActivityLogLocked(log, out: &out)
                    case .toolOutput(let output, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.liveOutput(output))
                    case .questionPrompts(let prompts, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        capturedPrompts = prompts
                        out.append(.questionPrompts(prompts))
                    case .stepFinish(let sid, let reason, let usage):
                        updateConversationIDLocked(sid, out: &out)
                        recordUsageLocked(usage, out: &out)
                        if reason?.lowercased() == "stop" {
                            finalResultSuccess = true
                        }
                    case .error(let msg, let sid):
                        updateConversationIDLocked(sid, out: &out)
                        finalResultSuccess = false
                        finalResultError = msg
                    }
                }

            case .pi:
                let events = PiStreamEvent.parseAll(line: lineData)
                for parsed in events {
                    switch parsed {
                    case .session(let sid):
                        updateConversationIDLocked(sid, out: &out)
                    case .model(let model):
                        recordModelLocked(model, out: &out)
                    case .textDelta(let delta):
                        piStreamedAnyDelta = true
                        appendStreamedDeltaLocked(delta, out: &out)
                    case .toolActivity(let label, let log):
                        if label != nil, !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.activity(label))
                        recordActivityLogLocked(log, out: &out)
                    case .toolOutput(let output):
                        if !accumulatedText.isEmpty { sawToolSinceLastText = true }
                        out.append(.liveOutput(output))
                    case .questionPrompts(let prompts):
                        capturedPrompts = prompts
                        out.append(.questionPrompts(prompts))
                    case .assistantText(let text, let usage):
                        recordUsageLocked(usage, out: &out)
                        if !piStreamedAnyDelta && !text.isEmpty {
                            if !accumulatedText.isEmpty && !accumulatedText.hasSuffix("\n") {
                                accumulatedText.append("\n\n")
                                out.append(.textDelta("\n\n"))
                            }
                            sawToolSinceLastText = false
                            accumulatedText.append(text)
                            out.append(.textDelta(text))
                        }
                    case .usage(let usage):
                        recordUsageLocked(usage, out: &out)
                    case .completed:
                        if finalResultSuccess == nil {
                            finalResultSuccess = true
                        }
                    case .error(let msg):
                        finalResultSuccess = false
                        finalResultError = msg
                    }
                }
            }
            return out
        }
        for u in updates { onUpdate(u) }
    }

    func finish(exitCode: Int32, stderrText: String) -> ChatableTurnOutcome {
        lock.withLock {
            let succeeded = (finalResultSuccess == true) || (finalResultSuccess == nil && exitCode == 0)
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
                return .success(ChatableTurnResult(
                    conversationID: capturedConversationID,
                    responseText: finalText,
                    usage: capturedUsage,
                    promptChoices: finalPrompts
                ))
            }

            if let errorMessage = finalResultError, !errorMessage.isEmpty {
                return .failure(errorMessage)
            }
            let cleanedStderr = ChatableANSI.strippingEscapeCodes(from: stderrText).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedStderr.isEmpty {
                if agent == .agy && AgentUsageSnapshot.isAgySignInMessage(cleanedStderr) {
                    return .failure("Session `agy` non connectée. Authentifie-toi dans un terminal avec `agy`.")
                }
                return .failure(cleanedStderr)
            }
            return .failure("`\(agent.rawValue)` s’est terminé avec le code \(exitCode).")
        }
    }
}

/// Interruptible backoff waiter for remote Chatable reconnects; wakes immediately on macOS wake,
/// screen wake, network recovery, or explicit cancellation/detach.
private final class ChatableReconnectWaiter: @unchecked Sendable {
    private let condition = NSCondition()
    private var signalled = false
    private var stopped = false
    private let monitorQueue = DispatchQueue(label: "Mimpli.ChatableReconnect", qos: .utility)
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var lastSignature: String?

    init() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.wake()
        }
        screenWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.wake()
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let interfaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let sig = "\(path.status)|\(interfaces)"
            let previous = self.lastSignature
            self.lastSignature = sig
            if previous != nil, previous != sig, path.status == .satisfied {
                self.wake()
            }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }

    deinit {
        stop()
    }

    func wake() {
        condition.lock()
        signalled = true
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: TimeInterval, shouldStop: () -> Bool) {
        let deadline = Date().addingTimeInterval(max(0.01, timeout))
        condition.lock()
        signalled = false
        while !stopped && !signalled && !shouldStop() {
            if !condition.wait(until: deadline) {
                break
            }
        }
        condition.unlock()
    }

    func stop() {
        condition.lock()
        stopped = true
        signalled = true
        condition.broadcast()
        condition.unlock()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let wakeObserver {
            workspaceCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let screenWakeObserver {
            workspaceCenter.removeObserver(screenWakeObserver)
            self.screenWakeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
    }
}

private final class ChatableProcessTurnHandle: ChatableTurnHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var finished = false
    private var wakeupHandler: (() -> Void)?
    private var remoteCancelHandler: (() -> Void)?
    private var remoteCancelSent = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func setWakeup(_ handler: @escaping () -> Void) {
        lock.lock()
        wakeupHandler = handler
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled { handler() }
    }

    func setRemoteCancelHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        remoteCancelHandler = handler
        lock.unlock()
    }

    func launch(process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
        self.process = process
        return true
    }

    func clearProcess() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func markFinished() {
        lock.lock()
        finished = true
        process = nil
        wakeupHandler = nil
        remoteCancelHandler = nil
        lock.unlock()
    }

    func cancel() {
        stop(cancelRemoteAgent: true)
    }

    func detach() {
        stop(cancelRemoteAgent: false)
    }

    private func stop(cancelRemoteAgent: Bool) {
        lock.lock()
        cancelled = true
        let running = finished ? nil : process
        let wakeup = wakeupHandler
        let remoteCancel: (() -> Void)?
        if cancelRemoteAgent && !finished && !remoteCancelSent {
            remoteCancelSent = true
            remoteCancel = remoteCancelHandler
        } else {
            remoteCancel = nil
        }
        lock.unlock()

        wakeup?()
        if let running, running.isRunning {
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
        remoteCancel?()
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

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

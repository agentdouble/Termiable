import Foundation

// MARK: - OpenCode NDJSON Parser

/// Pure NDJSON parser for `opencode run --format json`.
public enum OpenCodeStreamEvent: Equatable, Sendable {
    case session(String)
    case model(String)
    case text(String, sessionID: String?)
    case toolActivity(String?, log: String?, sessionID: String?)
    case toolOutput(String, sessionID: String?)
    case questionPrompts([ChatableQuestionPrompt], sessionID: String?)
    case stepFinish(sessionID: String?, reason: String?, usage: ChatableUsageSummary?)
    case error(String, sessionID: String?)

    public static func parse(line data: Data) -> OpenCodeStreamEvent? {
        parseAll(line: data).first
    }

    public static func parseAll(line data: Data) -> [OpenCodeStreamEvent] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = (json["type"] as? String)?.lowercased() else {
            return []
        }

        let part = json["part"] as? [String: Any]
        let sid = cleaned((json["sessionID"] as? String)
            ?? (json["session_id"] as? String)
            ?? (part?["sessionID"] as? String)
            ?? (part?["session_id"] as? String))

        switch type {
        case "step_start", "step-start":
            var events: [OpenCodeStreamEvent] = []
            if let sid { events.append(.session(sid)) }
            if let model = extractModel(json: json, part: part) {
                events.append(.model(model))
            }
            return events

        case "text":
            let text = (part?["text"] as? String)
                ?? (part?["delta"] as? String)
                ?? (json["text"] as? String)
            var events: [OpenCodeStreamEvent] = []
            if let model = extractModel(json: json, part: part) {
                events.append(.model(model))
            }
            if let text, !text.isEmpty {
                events.append(.text(text, sessionID: sid))
            } else if let sid, events.isEmpty {
                events.append(.session(sid))
            }
            return events

        case "reasoning", "thinking":
            return [.toolActivity("Réflexion…", log: nil, sessionID: sid)]

        case "tool_use", "tool":
            let toolName = cleaned((part?["tool"] as? String)
                ?? (part?["name"] as? String)
                ?? (json["tool"] as? String)) ?? "outil"
            let state = part?["state"] as? [String: Any]
            let status = (state?["status"] as? String ?? "").lowercased()
            let input = (state?["input"] as? [String: Any]) ?? (part?["input"] as? [String: Any])
            let title = cleaned(state?["title"] as? String)
            let output = state?["output"] as? String
            let toolError = cleaned(state?["error"] as? String)

            let lowerTool = toolName.lowercased()
            if lowerTool == "question" || lowerTool == "ask_question" || lowerTool == "askuserquestion" {
                let prompts = ChatableQuestionDetector.parseStructuredQuestions(from: input)
                if !prompts.isEmpty {
                    return [.questionPrompts(prompts, sessionID: sid)]
                }
            }

            let label = describeTool(name: toolName, input: input, title: title)
            if status == "completed" {
                var events: [OpenCodeStreamEvent] = [.toolActivity(nil, log: label, sessionID: sid)]
                if let preview = ChatableAgyStreamEvent.previewOutput(output) {
                    events.append(.toolOutput(preview, sessionID: sid))
                }
                return events
            }
            if status == "error" {
                var events: [OpenCodeStreamEvent] = [.toolActivity(nil, log: label, sessionID: sid)]
                if let preview = ChatableAgyStreamEvent.previewOutput(toolError ?? output) {
                    events.append(.toolOutput(preview, sessionID: sid))
                }
                return events
            }
            return [.toolActivity("\(label)…", log: nil, sessionID: sid)]

        case "step_finish", "step-finish":
            var events: [OpenCodeStreamEvent] = []
            if let model = extractModel(json: json, part: part) {
                events.append(.model(model))
            }
            let reason = cleaned((part?["reason"] as? String) ?? (json["reason"] as? String))
            let usage = parseUsage(part: part, json: json)
            events.append(.stepFinish(sessionID: sid, reason: reason, usage: usage))
            return events

        case "error":
            let errDict = (json["error"] as? [String: Any]) ?? (part?["error"] as? [String: Any])
            let errData = errDict?["data"] as? [String: Any]
            let msg = cleaned(errData?["message"] as? String)
                ?? cleaned(errDict?["message"] as? String)
                ?? cleaned(json["error"] as? String)
                ?? cleaned(part?["error"] as? String)
                ?? cleaned(json["message"] as? String)
                ?? cleaned(errDict?["name"] as? String)
                ?? "OpenCode a retourné une erreur."
            return [.error(msg, sessionID: sid)]

        default:
            if let sid { return [.session(sid)] }
            return []
        }
    }

    public static func describeTool(name: String, input: [String: Any]?, title: String? = nil) -> String {
        let lower = name.lowercased()
        let pathParam = (input?["filePath"] as? String)
            ?? (input?["file_path"] as? String)
            ?? (input?["path"] as? String)
            ?? (input?["target"] as? String)
        let basename = pathParam.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }

        switch lower {
        case "read", "view":
            return basename.map { "Lecture de \($0)" } ?? "Lecture d’un fichier"
        case "write":
            return basename.map { "Écriture de \($0)" } ?? "Écriture d’un fichier"
        case "edit", "multiedit", "patch", "apply_patch":
            return basename.map { "Modification de \($0)" } ?? "Modification d’un fichier"
        case "grep":
            if let pattern = (input?["pattern"] as? String) ?? (input?["query"] as? String), !pattern.isEmpty {
                return "Recherche « \(truncate(pattern, limit: 28)) »"
            }
            return "Recherche dans le code"
        case "glob", "list", "ls", "find":
            if let pattern = input?["pattern"] as? String, !pattern.isEmpty {
                return "Exploration \(truncate(pattern, limit: 28))"
            }
            return basename.map { "Exploration de \($0)" } ?? "Exploration des fichiers"
        case "bash", "shell", "terminal":
            if let cmd = input?["command"] as? String, !cmd.isEmpty {
                let firstLine = cmd.components(separatedBy: .newlines).first ?? cmd
                return "Commande : \(truncate(firstLine, limit: 42))"
            }
            return title ?? "Exécution d’une commande"
        case "webfetch", "websearch", "fetch":
            return "Recherche en ligne"
        case "task", "subagent", "agent":
            return "Sous-agent"
        default:
            if let title, !title.isEmpty {
                return truncate(title, limit: 48)
            }
            return "Action : \(name)"
        }
    }

    private static func extractModel(json: [String: Any], part: [String: Any]?) -> String? {
        if let direct = cleaned((part?["model"] as? String) ?? (json["model"] as? String)) {
            return direct
        }
        let modelID = cleaned((part?["modelID"] as? String) ?? (json["modelID"] as? String))
        let providerID = cleaned((part?["providerID"] as? String) ?? (json["providerID"] as? String))
        if let modelID {
            if let providerID, !modelID.contains("/") {
                return "\(providerID)/\(modelID)"
            }
            return modelID
        }
        return nil
    }

    private static func parseUsage(part: [String: Any]?, json: [String: Any]) -> ChatableUsageSummary? {
        let tokens = (part?["tokens"] as? [String: Any]) ?? (json["tokens"] as? [String: Any])
        let cost = doubleValue(part?["cost"]) ?? doubleValue(json["cost"])
        guard tokens != nil || cost != nil else { return nil }
        let input = intValue(tokens?["input"]) ?? 0
        let output = (intValue(tokens?["output"]) ?? 0) + (intValue(tokens?["reasoning"]) ?? 0)
        let cache = tokens?["cache"] as? [String: Any]
        let cached = (intValue(cache?["read"]) ?? 0) + (intValue(cache?["write"]) ?? 0)
        let summary = ChatableUsageSummary(
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cached,
            costUSD: (cost ?? 0) > 0 ? cost : nil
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

// MARK: - Pi NDJSON Parser

/// Pure NDJSON parser for `pi --mode json`.
public enum PiStreamEvent: Equatable, Sendable {
    case session(String)
    case model(String)
    case textDelta(String)
    case toolActivity(String?, log: String?)
    case toolOutput(String)
    case questionPrompts([ChatableQuestionPrompt])
    case assistantText(String, usage: ChatableUsageSummary?)
    case usage(ChatableUsageSummary)
    case completed
    case error(String)

    public static func parse(line data: Data) -> PiStreamEvent? {
        parseAll(line: data).first
    }

    public static func parseAll(line data: Data) -> [PiStreamEvent] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = (json["type"] as? String)?.lowercased() else {
            return []
        }

        switch type {
        case "session":
            if let id = cleaned(json["id"] as? String) {
                return [.session(id)]
            }
            return []

        case "message_start":
            guard let message = json["message"] as? [String: Any],
                  (message["role"] as? String) == "assistant" else { return [] }
            if let model = extractModel(from: message) {
                return [.model(model)]
            }
            return []

        case "message_update":
            var events: [PiStreamEvent] = []
            if let usage = parseUsage(json["usage"] as? [String: Any]) {
                events.append(.usage(usage))
            }
            guard let sub = json["assistantMessageEvent"] as? [String: Any],
                  let subType = (sub["type"] as? String)?.lowercased() else {
                return events
            }
            switch subType {
            case "text_delta":
                if let delta = sub["delta"] as? String, !delta.isEmpty {
                    events.append(.textDelta(delta))
                }
            case "thinking_start", "thinking_delta":
                events.append(.toolActivity("Réflexion…", log: nil))
            case "thinking_end":
                events.append(.toolActivity(nil, log: nil))
            case "toolcall_start":
                let name = cleaned(sub["toolName"] as? String) ?? "outil"
                events.append(.toolActivity("\(describeTool(name: name, args: nil))…", log: nil))
            case "error":
                let errDict = sub["error"] as? [String: Any]
                let msg = cleaned(errDict?["errorMessage"] as? String)
                    ?? cleaned(errDict?["message"] as? String)
                    ?? cleaned(sub["error"] as? String)
                    ?? "Pi a retourné une erreur."
                events.append(.error(msg))
            default:
                break
            }
            return events

        case "tool_execution_start":
            let name = cleaned(json["toolName"] as? String) ?? "outil"
            let args = json["args"] as? [String: Any]
            let lower = name.lowercased()
            if lower == "ask_question" || lower == "askuserquestion" || lower == "question" {
                let prompts = ChatableQuestionDetector.parseStructuredQuestions(from: args)
                if !prompts.isEmpty {
                    return [.questionPrompts(prompts)]
                }
            }
            let label = describeTool(name: name, args: args)
            return [.toolActivity("\(label)…", log: label)]

        case "tool_execution_update":
            if let preview = extractToolResultPreview(json["partialResult"]) {
                return [.toolOutput(preview)]
            }
            return []

        case "tool_execution_end":
            var events: [PiStreamEvent] = [.toolActivity(nil, log: nil)]
            if let preview = extractToolResultPreview(json["result"]) {
                events.append(.toolOutput(preview))
            }
            return events

        case "message_end":
            guard let message = json["message"] as? [String: Any],
                  (message["role"] as? String) == "assistant" else { return [] }
            var events: [PiStreamEvent] = []
            if let model = extractModel(from: message) {
                events.append(.model(model))
            }
            let usage = parseUsage(message["usage"] as? [String: Any])
            let stopReason = (message["stopReason"] as? String ?? "").lowercased()
            if let errorMessage = cleaned(message["errorMessage"] as? String) {
                if let usage { events.append(.usage(usage)) }
                events.append(.error(errorMessage))
                return events
            }
            if stopReason == "error" {
                if let usage { events.append(.usage(usage)) }
                events.append(.error("Pi a terminé sur une erreur."))
                return events
            }
            let combined = extractAssistantText(from: message)
            if !combined.isEmpty || usage != nil {
                events.append(.assistantText(combined, usage: usage))
            }
            return events

        case "auto_retry_start":
            let attempt = intValue(json["attempt"]) ?? 1
            let maxAttempts = intValue(json["maxAttempts"]) ?? 3
            return [.toolActivity("Nouvelle tentative (\(attempt)/\(maxAttempts))…", log: nil)]

        case "auto_retry_end":
            if (json["success"] as? Bool) == false {
                let msg = cleaned(json["finalError"] as? String) ?? "Échec après plusieurs tentatives."
                return [.error(msg)]
            }
            return [.toolActivity(nil, log: nil)]

        case "compaction_start":
            return [.toolActivity("Compaction du contexte…", log: nil)]

        case "compaction_end":
            return [.toolActivity(nil, log: nil)]

        case "agent_settled":
            if (json["aborted"] as? Bool) == true {
                return [.error("Exécution interrompue.")]
            }
            return [.completed]

        case "agent_end":
            if (json["willRetry"] as? Bool) == true {
                return []
            }
            return [.completed]

        default:
            return []
        }
    }

    public static func describeTool(name: String, args: [String: Any]?) -> String {
        let lower = name.lowercased()
        let pathParam = (args?["path"] as? String)
            ?? (args?["file_path"] as? String)
            ?? (args?["filePath"] as? String)
        let basename = pathParam.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }

        switch lower {
        case "read":
            return basename.map { "Lecture de \($0)" } ?? "Lecture d’un fichier"
        case "write":
            return basename.map { "Écriture de \($0)" } ?? "Écriture d’un fichier"
        case "edit":
            return basename.map { "Modification de \($0)" } ?? "Modification d’un fichier"
        case "bash", "powershell":
            if let cmd = args?["command"] as? String, !cmd.isEmpty {
                let firstLine = cmd.components(separatedBy: .newlines).first ?? cmd
                return "Commande : \(truncate(firstLine, limit: 42))"
            }
            return "Exécution d’une commande"
        case "grep":
            if let pattern = (args?["pattern"] as? String) ?? (args?["query"] as? String), !pattern.isEmpty {
                return "Recherche « \(truncate(pattern, limit: 28)) »"
            }
            return "Recherche dans le code"
        case "find", "ls":
            if let pattern = args?["pattern"] as? String, !pattern.isEmpty {
                return "Exploration \(truncate(pattern, limit: 28))"
            }
            return basename.map { "Exploration de \($0)" } ?? "Exploration des fichiers"
        case "codemode":
            return "Exécution codemode"
        case "tool_search":
            return "Recherche d’outils"
        default:
            return "Action : \(name)"
        }
    }

    private static func extractModel(from message: [String: Any]) -> String? {
        guard let model = cleaned(message["model"] as? String) else { return nil }
        if let provider = cleaned(message["provider"] as? String), !model.contains("/") {
            return "\(provider)/\(model)"
        }
        return model
    }

    private static func extractAssistantText(from message: [String: Any]) -> String {
        if let direct = message["content"] as? String {
            return direct
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return "" }
        return blocks.compactMap { block -> String? in
            guard (block["type"] as? String) == "text" else { return nil }
            return block["text"] as? String
        }.joined()
    }

    private static func extractToolResultPreview(_ raw: Any?) -> String? {
        if let str = raw as? String {
            return ChatableAgyStreamEvent.previewOutput(str)
        }
        guard let dict = raw as? [String: Any] else { return nil }
        if let content = dict["content"] as? [[String: Any]] {
            let combined = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return ChatableAgyStreamEvent.previewOutput(combined)
        }
        if let str = dict["content"] as? String {
            return ChatableAgyStreamEvent.previewOutput(str)
        }
        return nil
    }

    private static func parseUsage(_ dict: [String: Any]?) -> ChatableUsageSummary? {
        guard let dict else { return nil }
        let input = intValue(dict["input"]) ?? intValue(dict["input_tokens"]) ?? 0
        let output = (intValue(dict["output"]) ?? intValue(dict["output_tokens"]) ?? 0)
            + (intValue(dict["reasoning"]) ?? 0)
        let cached = (intValue(dict["cacheRead"]) ?? intValue(dict["cache_read"]) ?? 0)
            + (intValue(dict["cacheWrite"]) ?? intValue(dict["cache_write"]) ?? 0)
        let costDict = dict["cost"] as? [String: Any]
        let cost = doubleValue(costDict?["total"]) ?? doubleValue(dict["cost_usd"])
        let summary = ChatableUsageSummary(
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cached,
            costUSD: (cost ?? 0) > 0 ? cost : nil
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

enum ChatableANSI {
    static func strippingEscapeCodes(from text: String) -> String {
        text.replacingOccurrences(of: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
    }
}

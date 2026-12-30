import AppUI
import RemoteSSH
import AgentsCore
import Foundation

public struct ChatableModelOption: Equatable, Sendable {
    public let id: String
    public let label: String
    /// Efforts this model accepts: `nil` = any effort of the agent, empty = none can be passed.
    public let efforts: [String]?

    public init(id: String, label: String, efforts: [String]? = nil) {
        self.id = id
        self.label = label
        self.efforts = efforts
    }
}

public struct ChatableAgentConfigSnapshot: Equatable, Sendable {
    public let agent: SessionAgent
    public let configuredModel: String?
    public let configuredEffort: String?
    public let availableModels: [ChatableModelOption]
    public let availableEfforts: [String]
    public let isFallback: Bool
    /// `false` while the agent's model list is unknown: a model missing from it may still exist.
    public let hasModelCatalog: Bool
    /// `false` once the agent is known to be missing from the machine, or signed out.
    public var isAvailable = true

    public init(
        agent: SessionAgent,
        configuredModel: String?,
        configuredEffort: String?,
        availableModels: [ChatableModelOption],
        availableEfforts: [String],
        isFallback: Bool = false,
        hasModelCatalog: Bool = true
    ) {
        self.agent = agent
        self.configuredModel = configuredModel
        self.configuredEffort = configuredEffort
        self.availableModels = availableModels
        self.availableEfforts = availableEfforts
        self.isFallback = isFallback
        self.hasModelCatalog = hasModelCatalog
    }
}

/// Discovers each agent's real configured model, reasoning effort, and selectable options (locally or over SSH).
public enum ChatableAgentConfigResolver {
    public static let builtInCodexModels: [ChatableModelOption] = [
        ChatableModelOption(
            id: "gpt-6.3-astra",
            label: "GPT-6.3-Astra",
            efforts: ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
        ),
        ChatableModelOption(
            id: "gpt-6.2-sol",
            label: "GPT-6.2-Sol",
            efforts: ["low", "medium", "high", "xhigh", "max", "ultra"]
        ),
        ChatableModelOption(
            id: "gpt-6.1-terra",
            label: "GPT-6.1 Terra",
            efforts: ["low", "medium", "high", "xhigh", "max", "ultra"]
        ),
        ChatableModelOption(
            id: "gpt-6-luna",
            label: "GPT-6-Luna",
            efforts: ["low", "medium", "high", "xhigh", "max"]
        ),
    ]

    public static func defaultEfforts(for agent: SessionAgent) -> [String] {
        switch agent {
        case .agy: return ["none", "low", "medium", "high", "xhigh", "max"]
        case .claude: return ["low", "medium", "high", "xhigh", "max"]
        case .codex: return ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
        case .opencode: return ["low", "medium", "high", "xhigh", "max"]
        case .pi: return ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
        }
    }

    public static func loadLocal(
        for agent: SessionAgent,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        includeCLIDiscovery: Bool = true
    ) -> ChatableAgentConfigSnapshot {
        switch agent {
        case .agy:
            let settingsURL = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
            let data = try? Data(contentsOf: settingsURL)
            let parsed = parseAgySettings(data)
            var models = includeCLIDiscovery ? fetchLocalAgyModels() : []
            let hasCatalog = !models.isEmpty
            if !hasCatalog, let current = parsed.model,
               !models.contains(where: { $0.id == current || $0.label.caseInsensitiveCompare(current) == .orderedSame }) {
                models.insert(ChatableModelOption(id: current, label: current, efforts: agyEfforts(forModel: current)), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .agy,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .agy),
                hasModelCatalog: hasCatalog
            )

        case .claude:
            let settingsURL = home.appendingPathComponent(".claude/settings.json")
            let data = try? Data(contentsOf: settingsURL)
            let parsed = parseClaudeSettings(data)
            var models: [ChatableModelOption] = [
                ChatableModelOption(id: "opus", label: "Opus"),
                ChatableModelOption(id: "sonnet", label: "Sonnet"),
                ChatableModelOption(id: "haiku", label: "Haiku"),
            ]
            if let current = parsed.model,
               !models.contains(where: { $0.id.caseInsensitiveCompare(current) == .orderedSame }) {
                models.insert(ChatableModelOption(id: current, label: current), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .claude,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .claude)
            )

        case .codex:
            let configURL = home.appendingPathComponent(".codex/config.toml")
            let text = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
            let parsed = parseCodexConfig(text)
            let cache = try? Data(contentsOf: home.appendingPathComponent(".codex/models_cache.json"))
            let catalog = parseCodexModelsCache(cache)
            let models = codexModels(configured: parsed.model, cache: catalog)
            return ChatableAgentConfigSnapshot(
                agent: .codex,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .codex),
                hasModelCatalog: !catalog.isEmpty
            )

        case .opencode:
            let configData = readFirstExisting(in: home, paths: [
                ".config/opencode/opencode.jsonc",
                ".config/opencode/opencode.json",
            ])
            let parsed = parseOpenCodeConfig(configData)
            let cliModels = includeCLIDiscovery ? fetchLocalOpenCodeModels() : []
            let hasCatalog = !cliModels.isEmpty
            var models = hasCatalog ? cliModels : parsed.models
            if !hasCatalog, let current = parsed.model,
               !models.contains(where: { $0.id.caseInsensitiveCompare(current) == .orderedSame }) {
                models.insert(ChatableModelOption(id: current, label: current), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .opencode,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .opencode),
                hasModelCatalog: hasCatalog
            )

        case .pi:
            let settingsData = try? Data(contentsOf: home.appendingPathComponent(".pi/agent/settings.json"))
            let parsed = parsePiSettings(settingsData)
            let cliModels = includeCLIDiscovery ? fetchLocalPiModels() : []
            let hasCatalog = !cliModels.isEmpty
            var models = cliModels
            if !hasCatalog {
                let customData = try? Data(contentsOf: home.appendingPathComponent(".pi/agent/models.json"))
                models = parsePiModelsConfig(customData)
                if let current = parsed.model,
                   !models.contains(where: { $0.id.caseInsensitiveCompare(current) == .orderedSame }) {
                    models.insert(ChatableModelOption(id: current, label: current), at: 0)
                }
            }
            return ChatableAgentConfigSnapshot(
                agent: .pi,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .pi),
                hasModelCatalog: hasCatalog
            )
        }
    }

    public static func loadRemote(for agent: SessionAgent, connection: SSHConnection) -> ChatableAgentConfigSnapshot {
        let script = """
        import json, os, shutil, subprocess, sys
        agent = sys.argv[1]
        out = {"model": None, "effort": None, "models_raw": ""}
        if agent == "agy":
            path = os.path.expanduser("~/.gemini/antigravity-cli/settings.json")
            if os.path.isfile(path):
                try:
                    data = json.load(open(path, "r", encoding="utf-8"))
                    out["model"] = data.get("model")
                    out["effort"] = data.get("effort")
                except Exception:
                    pass
            exe = shutil.which("agy")
            if exe:
                try:
                    env = dict(os.environ)
                    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                    env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = env.get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1")
                    proc = subprocess.run([exe, "models"], capture_output=True, text=True, timeout=6, env=env)
                    if proc.returncode == 0:
                        out["models_raw"] = proc.stdout
                except Exception:
                    pass
        elif agent == "claude":
            path = os.path.expanduser("~/.claude/settings.json")
            if os.path.isfile(path):
                try:
                    data = json.load(open(path, "r", encoding="utf-8"))
                    out["model"] = data.get("model")
                    out["effort"] = data.get("effortLevel") or data.get("reasoningEffort")
                except Exception:
                    pass
        elif agent == "codex":
            path = os.path.expanduser("~/.codex/config.toml")
            if os.path.isfile(path):
                try:
                    out["codex_toml"] = open(path, "r", encoding="utf-8").read()
                except Exception:
                    pass
            try:
                cache = json.load(open(os.path.expanduser("~/.codex/models_cache.json"), "r", encoding="utf-8"))
                out["codex_models"] = [{k: m.get(k) for k in ("slug", "display_name", "visibility", "supported_reasoning_levels")} for m in cache["models"]]
            except Exception:
                pass
        elif agent == "opencode":
            for rel in ("~/.config/opencode/opencode.jsonc", "~/.config/opencode/opencode.json"):
                path = os.path.expanduser(rel)
                if os.path.isfile(path):
                    try:
                        out["opencode_config"] = open(path, "r", encoding="utf-8").read()
                    except Exception:
                        pass
                    break
            exe = shutil.which("opencode")
            if exe:
                try:
                    proc = subprocess.run([exe, "models"], capture_output=True, text=True, timeout=8)
                    if proc.returncode == 0:
                        out["models_raw"] = proc.stdout
                except Exception:
                    pass
        elif agent == "pi":
            path = os.path.expanduser("~/.pi/agent/settings.json")
            if os.path.isfile(path):
                try:
                    out["pi_settings"] = open(path, "r", encoding="utf-8").read()
                except Exception:
                    pass
            exe = shutil.which("pi")
            if exe:
                try:
                    proc = subprocess.run([exe, "--list-models", "--offline"], capture_output=True, text=True, timeout=8)
                    if proc.returncode == 0:
                        out["models_raw"] = proc.stdout
                except Exception:
                    pass
        print(json.dumps(out))
        """
        let raw: Data?
        if RemoteExecution.isWindows(connection, detectIfNeeded: true) {
            raw = try? RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.agentConfigCommand(for: agent),
                timeout: 12
            )
        } else {
            raw = try? RemoteExecution.run(
                connection,
                command: ShellQuote.command(["python3", "-c", script, agent.rawValue]),
                timeout: 10
            )
        }
        guard let raw,
              let dict = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            let fallbackModels: [ChatableModelOption]
            switch agent {
            case .claude:
                fallbackModels = [
                    ChatableModelOption(id: "opus", label: "Opus"),
                    ChatableModelOption(id: "sonnet", label: "Sonnet"),
                    ChatableModelOption(id: "haiku", label: "Haiku"),
                ]
            case .codex:
                fallbackModels = builtInCodexModels
            default:
                fallbackModels = []
            }
            return ChatableAgentConfigSnapshot(
                agent: agent,
                configuredModel: nil,
                configuredEffort: nil,
                availableModels: fallbackModels,
                availableEfforts: defaultEfforts(for: agent),
                isFallback: true,
                hasModelCatalog: agent == .claude
            )
        }

        switch agent {
        case .agy:
            let model = cleaned(dict["model"] as? String)
            let effort = cleaned(dict["effort"] as? String) ?? inferredEffort(fromAgyModelLabel: model)
            var models = parseAgyModelsOutput((dict["models_raw"] as? String) ?? "")
            let hasCatalog = !models.isEmpty
            if !hasCatalog, let model,
               !models.contains(where: { $0.id == model || $0.label.caseInsensitiveCompare(model) == .orderedSame }) {
                models.insert(ChatableModelOption(id: model, label: model, efforts: agyEfforts(forModel: model)), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .agy,
                configuredModel: model,
                configuredEffort: effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .agy),
                hasModelCatalog: hasCatalog
            )

        case .claude:
            let model = cleaned(dict["model"] as? String)
            let effort = cleaned(dict["effort"] as? String)
            var models: [ChatableModelOption] = [
                ChatableModelOption(id: "opus", label: "Opus"),
                ChatableModelOption(id: "sonnet", label: "Sonnet"),
                ChatableModelOption(id: "haiku", label: "Haiku"),
            ]
            if let model,
               !models.contains(where: { $0.id.caseInsensitiveCompare(model) == .orderedSame }) {
                models.insert(ChatableModelOption(id: model, label: model), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .claude,
                configuredModel: model,
                configuredEffort: effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .claude)
            )

        case .codex:
            let toml = (dict["codex_toml"] as? String) ?? ""
            let parsed = parseCodexConfig(toml)
            let cache = (dict["codex_models"] as? [[String: Any]])
                .flatMap { try? JSONSerialization.data(withJSONObject: ["models": $0]) }
            let catalog = parseCodexModelsCache(cache)
            let models = codexModels(configured: parsed.model, cache: catalog)
            return ChatableAgentConfigSnapshot(
                agent: .codex,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .codex),
                hasModelCatalog: !catalog.isEmpty
            )

        case .opencode:
            let configText = dict["opencode_config"] as? String
            let parsed = parseOpenCodeConfig(configText.map { Data($0.utf8) })
            let cliModels = parseOpenCodeModelsOutput((dict["models_raw"] as? String) ?? "")
            let hasCatalog = !cliModels.isEmpty
            var models = hasCatalog ? cliModels : parsed.models
            if !hasCatalog, let current = parsed.model,
               !models.contains(where: { $0.id.caseInsensitiveCompare(current) == .orderedSame }) {
                models.insert(ChatableModelOption(id: current, label: current), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .opencode,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .opencode),
                hasModelCatalog: hasCatalog
            )

        case .pi:
            let settingsText = dict["pi_settings"] as? String
            let parsed = parsePiSettings(settingsText.map { Data($0.utf8) })
            let cliModels = parsePiModelsOutput((dict["models_raw"] as? String) ?? "")
            let hasCatalog = !cliModels.isEmpty
            var models = cliModels
            if !hasCatalog, let current = parsed.model,
               !models.contains(where: { $0.id.caseInsensitiveCompare(current) == .orderedSame }) {
                models.insert(ChatableModelOption(id: current, label: current), at: 0)
            }
            return ChatableAgentConfigSnapshot(
                agent: .pi,
                configuredModel: parsed.model,
                configuredEffort: parsed.effort,
                availableModels: models,
                availableEfforts: defaultEfforts(for: .pi),
                hasModelCatalog: hasCatalog
            )
        }
    }

    // MARK: - Pure Parsers (Unit-Tested)

    public static func parseAgySettings(_ data: Data?) -> (model: String?, effort: String?) {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        let model = cleaned(json["model"] as? String)
        let explicitEffort = cleaned(json["effort"] as? String)
        return (model, explicitEffort ?? inferredEffort(fromAgyModelLabel: model))
    }

    public static func inferredEffort(fromAgyModelLabel label: String?) -> String? {
        guard let label else { return nil }
        let lower = label.lowercased()
        for level in ["xhigh", "high", "medium", "low", "max", "none"] {
            if lower.contains("(\(level))") || lower.hasSuffix("-\(level)") {
                return level
            }
        }
        return nil
    }

    /// An AGY model carries its effort in its identifier (`…-high`) and the CLI refuses any other;
    /// models without one, and display names, accept none.
    static func agyEfforts(forModel id: String) -> [String] {
        guard !id.contains("("), let effort = inferredEffort(fromAgyModelLabel: id) else { return [] }
        return [effort]
    }

    public static func parseAgyModelsOutput(_ output: String) -> [ChatableModelOption] {
        var result: [ChatableModelOption] = []
        var seen = Set<String>()
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.contains("\t") else { continue }
            let parts = trimmed.split(separator: "\t", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, seen.insert(parts[0]).inserted else {
                continue
            }
            result.append(ChatableModelOption(id: parts[0], label: parts[1], efforts: agyEfforts(forModel: parts[0])))
        }
        return result
    }

    public static func parseClaudeSettings(_ data: Data?) -> (model: String?, effort: String?) {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        let model = cleaned(json["model"] as? String)
        var effort = cleaned(json["effortLevel"] as? String)
            ?? cleaned(json["reasoningEffort"] as? String)
        if effort == nil, let modelSettings = json["modelSettings"] as? [String: Any] {
            for (_, rawValue) in modelSettings {
                if let entry = rawValue as? [String: Any],
                   let level = cleaned(entry["effortLevel"] as? String) {
                    effort = level
                    break
                }
            }
        }
        return (model, effort)
    }

    public static func parseCodexConfig(_ toml: String) -> (model: String?, effort: String?) {
        var model: String?
        var effort: String?
        for rawLine in toml.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("[") { break } // Stop at first [section] table
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            var value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let comment = value.firstIndex(of: "#") {
                value = String(value[..<comment]).trimmingCharacters(in: .whitespaces)
            }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !value.isEmpty else { continue }
            if key == "model" { model = value }
            else if key == "model_reasoning_effort" { effort = value }
        }
        return (model, effort)
    }

    /// Models Codex offers in its own picker, from the catalog it caches in `~/.codex/models_cache.json`.
    public static func parseCodexModelsCache(_ data: Data?) -> [ChatableModelOption] {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["models"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let slug = cleaned(entry["slug"] as? String), entry["visibility"] as? String == "list" else { return nil }
            let efforts = (entry["supported_reasoning_levels"] as? [[String: Any]])?.compactMap { cleaned($0["effort"] as? String) }
            return ChatableModelOption(id: slug, label: cleaned(entry["display_name"] as? String) ?? slug, efforts: efforts)
        }
    }

    public static func stripJSONCComments(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var inString = false
        var escaped = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
                continue
            }
            if c == "/", i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    continue
                }
                if next == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    i = min(chars.count, i + 2)
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        // Remove trailing commas before } or ] (common in JSONC).
        return out.replacingOccurrences(of: #",\s*([}\]])"#, with: "$1", options: .regularExpression)
    }

    public static func parseOpenCodeConfig(_ data: Data?) -> (model: String?, effort: String?, models: [ChatableModelOption]) {
        guard let data, let raw = String(data: data, encoding: .utf8) else { return (nil, nil, []) }
        let sanitized = Data(stripJSONCComments(raw).utf8)
        guard let json = try? JSONSerialization.jsonObject(with: sanitized) as? [String: Any] else {
            return (nil, nil, [])
        }
        var model = cleaned(json["model"] as? String)
        var effort = cleaned(json["variant"] as? String)
        if let rawModel = model, let hash = rawModel.firstIndex(of: "#") {
            let base = cleaned(String(rawModel[..<hash]))
            let variant = cleaned(String(rawModel[rawModel.index(after: hash)...]))
            model = base
            if effort == nil { effort = variant }
        }
        var models: [ChatableModelOption] = []
        var seen = Set<String>()
        for key in ["providers", "provider"] {
            guard let providers = json[key] as? [String: Any] else { continue }
            for providerID in providers.keys.sorted() {
                guard let provider = providers[providerID] as? [String: Any],
                      let providerModels = provider["models"] as? [String: Any] else { continue }
                for modelID in providerModels.keys.sorted() {
                    let fullID = modelID.contains("/") ? modelID : "\(providerID)/\(modelID)"
                    guard seen.insert(fullID.lowercased()).inserted else { continue }
                    let label = cleaned((providerModels[modelID] as? [String: Any])?["name"] as? String)
                    models.append(ChatableModelOption(id: fullID, label: label.map { "\($0) (\(providerID))" } ?? fullID))
                }
            }
        }
        return (model, effort, models)
    }

    public static func parseOpenCodeModelsOutput(_ output: String) -> [ChatableModelOption] {
        var result: [ChatableModelOption] = []
        var seen = Set<String>()
        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.contains("/"),
                  !trimmed.contains(" "),
                  !trimmed.hasPrefix("http://"),
                  !trimmed.hasPrefix("https://"),
                  seen.insert(trimmed.lowercased()).inserted else {
                continue
            }
            result.append(ChatableModelOption(id: trimmed, label: trimmed))
        }
        return result
    }

    public static func parsePiSettings(_ data: Data?) -> (model: String?, effort: String?) {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        let provider = cleaned(json["defaultProvider"] as? String)
        let rawModel = cleaned(json["defaultModel"] as? String)
        let model: String?
        if let rawModel {
            if let provider, !rawModel.contains("/") {
                model = "\(provider)/\(rawModel)"
            } else {
                model = rawModel
            }
        } else {
            model = nil
        }
        let effort = cleaned(json["defaultThinkingLevel"] as? String)
        return (model, effort)
    }

    public static func parsePiModelsConfig(_ data: Data?) -> [ChatableModelOption] {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = json["providers"] as? [String: Any] else {
            return []
        }
        var result: [ChatableModelOption] = []
        var seen = Set<String>()
        for providerID in providers.keys.sorted() {
            guard let provider = providers[providerID] as? [String: Any],
                  let models = provider["models"] as? [[String: Any]] else { continue }
            for entry in models {
                guard let modelID = cleaned(entry["id"] as? String) else { continue }
                let fullID = modelID.contains("/") ? modelID : "\(providerID)/\(modelID)"
                guard seen.insert(fullID.lowercased()).inserted else { continue }
                let reasoning = entry["reasoning"] as? Bool
                let efforts: [String]? = (reasoning == false) ? [] : nil
                result.append(ChatableModelOption(id: fullID, label: fullID, efforts: efforts))
            }
        }
        return result
    }

    /// Parses the tabular output of `pi --list-models` (`provider model context max-out thinking images`).
    public static func parsePiModelsOutput(_ output: String) -> [ChatableModelOption] {
        var result: [ChatableModelOption] = []
        var seen = Set<String>()
        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let cols = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard cols.count >= 2 else { continue }
            if cols[0].caseInsensitiveCompare("provider") == .orderedSame
                && cols[1].caseInsensitiveCompare("model") == .orderedSame {
                continue
            }
            if cols[0].caseInsensitiveCompare("no") == .orderedSame
                || cols[0].caseInsensitiveCompare("warning:") == .orderedSame
                || cols[0].hasPrefix("/")
                || cols[0].hasPrefix("-") {
                continue
            }
            let provider = cols[0]
            let model = cols[1]
            guard !provider.isEmpty, !model.isEmpty else { continue }
            let fullID = model.contains("/") ? model : "\(provider)/\(model)"
            guard seen.insert(fullID.lowercased()).inserted else { continue }
            let thinkingToken = cols.count >= 5 ? cols[4].lowercased() : nil
            let efforts: [String]? = (thinkingToken == "no") ? [] : nil
            result.append(ChatableModelOption(id: fullID, label: fullID, efforts: efforts))
        }
        return result
    }

    private static func readFirstExisting(in home: URL, paths: [String]) -> Data? {
        for rel in paths {
            let url = home.appendingPathComponent(rel)
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return data
            }
        }
        return nil
    }

    /// Known Codex models stand in while the live cache is absent; a cached catalog decides alone what can be chosen.
    private static func codexModels(configured: String?, cache: [ChatableModelOption]) -> [ChatableModelOption] {
        guard cache.isEmpty else { return cache }
        var models = builtInCodexModels
        if let configured,
           !models.contains(where: { $0.id.caseInsensitiveCompare(configured) == .orderedSame }) {
            models.insert(ChatableModelOption(id: configured, label: configured), at: 0)
        }
        return models
    }

    private static func fetchLocalAgyModels() -> [ChatableModelOption] {
        guard let exe = UsageCommand.executable(named: "agy") else { return [] }
        let env = ChatableCLIClient.enrichedEnvironment(from: ProcessInfo.processInfo.environment)
        guard let result = try? SubprocessRunner.run(
            executableURL: exe,
            arguments: ["models"],
            environment: env,
            timeout: 6
        ), result.terminationStatus == 0 else {
            return []
        }
        return parseAgyModelsOutput(String(decoding: result.stdout, as: UTF8.self))
    }

    private static func fetchLocalOpenCodeModels() -> [ChatableModelOption] {
        guard let exe = UsageCommand.executable(named: "opencode") else { return [] }
        let env = ChatableCLIClient.enrichedEnvironment(from: ProcessInfo.processInfo.environment)
        guard let result = try? SubprocessRunner.run(
            executableURL: exe,
            arguments: ["models"],
            environment: env,
            timeout: 8
        ), result.terminationStatus == 0 else {
            return []
        }
        return parseOpenCodeModelsOutput(String(decoding: result.stdout, as: UTF8.self))
    }

    private static func fetchLocalPiModels() -> [ChatableModelOption] {
        guard let exe = UsageCommand.executable(named: "pi") else { return [] }
        let env = ChatableCLIClient.enrichedEnvironment(from: ProcessInfo.processInfo.environment)
        guard let result = try? SubprocessRunner.run(
            executableURL: exe,
            arguments: ["--list-models", "--offline"],
            environment: env,
            timeout: 8
        ), result.terminationStatus == 0 else {
            return []
        }
        return parsePiModelsOutput(String(decoding: result.stdout, as: UTF8.self))
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

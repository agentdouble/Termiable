import AgentsCore
import AppUI
import Foundation
import RemoteSSH

/// Finds which model workers really ran with, in the sessions kept by their CLI on the machine they ran on.
enum CTOWorkerModelReader {
    struct Conversation: Hashable, Sendable {
        let agent: SessionAgent
        let id: String
    }

    typealias Read = @Sendable ([Conversation], SSHConnection?) -> [Conversation: AgentModelUse]

    static let live: Read = { conversations, connection in
        guard let connection else {
            let store = AgentSessionModelStore()
            return conversations.reduce(into: [:]) { $0[$1] = store.lastUse(agent: $1.agent, conversationID: $1.id) }
        }
        let known = conversations.filter { conversation in
            switch conversation.agent {
            case .claude, .codex, .agy:
                return UUID(uuidString: conversation.id) != nil
            case .opencode, .pi:
                let trimmed = conversation.id.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && trimmed.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }
            }
        }
        let arguments = known.map { conversation in
            let id = (conversation.agent == .opencode || conversation.agent == .pi)
                ? conversation.id.trimmingCharacters(in: .whitespacesAndNewlines)
                : conversation.id.lowercased()
            return "\(conversation.agent.rawValue):\(id)"
        }
        guard !arguments.isEmpty else { return [:] }
        let output: Data?
        if RemoteExecution.isWindows(connection, detectIfNeeded: true) {
            output = try? RemoteExecution.runRaw(
                connection,
                command: WindowsRemoteAgentSupport.workerModelReaderCommand(
                    pythonScript: remoteScript,
                    arguments: arguments
                ),
                timeout: 20
            )
        } else {
            output = try? RemoteExecution.run(
                connection, command: ShellQuote.command(["python3", "-c", remoteScript] + arguments), timeout: 20
            )
        }
        guard let output else { return [:] }
        return parse(output, conversations: known)
    }

    static func parse(_ output: Data, conversations: [Conversation]) -> [Conversation: AgentModelUse] {
        guard let json = try? JSONSerialization.jsonObject(with: output) as? [String: [String: Any]] else { return [:] }
        return conversations.reduce(into: [:]) { result, conversation in
            let key = (conversation.agent == .opencode || conversation.agent == .pi)
                ? "\(conversation.agent.rawValue):\(conversation.id.trimmingCharacters(in: .whitespacesAndNewlines))"
                : "\(conversation.agent.rawValue):\(conversation.id.lowercased())"
            guard let entry = json[key] ?? json["\(conversation.agent.rawValue):\(conversation.id.lowercased())"],
                  let model = (entry["model"] as? String)?.nilIfBlank else { return }
            result[conversation] = AgentModelUse(model: model, effort: (entry["effort"] as? String)?.nilIfBlank)
        }
    }

    /// Same reading as `AgentSessionModelStore`, for a machine reached over SSH.
    static let remoteScript = #"""
    import glob, json, os, re, sqlite3, sys
    home = os.path.expanduser

    def rows(path, query):
        for mode in ("mode=ro", "immutable=1"):
            try:
                db = sqlite3.connect("file:" + path + "?" + mode, uri=True, timeout=0.2)
                try:
                    yield from db.execute(query)
                    return
                finally:
                    db.close()
            except sqlite3.Error:
                pass

    def claude(cid):
        for path in glob.glob(home("~/.claude/projects/*/" + cid + ".jsonl")):
            with open(path, "rb") as f:
                size = f.seek(0, os.SEEK_END)
                for length in (1 << 20, 1 << 25):
                    f.seek(max(0, size - length))
                    for line in reversed(f.read().split(b"\n")):
                        if b'"assistant"' not in line:
                            continue
                        try:
                            entry = json.loads(line)
                            model = entry["message"]["model"]
                        except Exception:
                            continue
                        if entry.get("type") == "assistant" and not entry.get("isSidechain") and model and model != "<synthetic>":
                            return model, entry.get("effort")
                    if size <= length:
                        break

    def codex(cid):
        paths = glob.glob(home("~/.codex/state_*.sqlite"))
        paths.sort(key=lambda p: int(re.sub(r"\D", "", os.path.basename(p)) or 0), reverse=True)
        for path in paths:
            for model, effort in rows(path, "SELECT model, reasoning_effort FROM threads WHERE id = '" + cid + "'"):
                if model:
                    return model, effort

    def agy(cid):
        path = home("~/.gemini/antigravity-cli/conversations/" + cid + ".db")
        if not os.path.isfile(path):
            return None
        for (data,) in rows(path, "SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 200"):
            found = [m.group(2) for m in re.finditer(rb"\xe2\x01([\x04-\x7f])([a-z0-9.-]+)\xf2\x01", data or b"", re.S) if len(m.group(2)) == m.group(1)[0]]
            if found:
                return found[-1].decode(), None

    def opencode(cid):
        path = home("~/.local/share/opencode/opencode.db")
        if not os.path.isfile(path):
            return None
        for (raw,) in rows(path, "SELECT data FROM message WHERE session_id = '" + cid + "' ORDER BY time_created DESC LIMIT 50"):
            try:
                entry = json.loads(raw)
                if entry.get("role") == "assistant" and entry.get("modelID"):
                    mid = entry["modelID"]
                    pid = entry.get("providerID") or ""
                    full = (pid + "/" + mid) if (pid and "/" not in mid) else mid
                    return full, entry.get("variant")
            except Exception:
                continue

    def pi(cid):
        for path in glob.glob(home("~/.pi/agent/sessions/*/*" + cid + ".jsonl")):
            model, effort = None, None
            with open(path, "rb") as f:
                size = f.seek(0, os.SEEK_END)
                for length in (1 << 20, 1 << 25):
                    f.seek(max(0, size - length))
                    for line in reversed(f.read().split(b"\n")):
                        try:
                            entry = json.loads(line)
                        except Exception:
                            continue
                        t = entry.get("type")
                        if effort is None and t == "thinking_level_change" and entry.get("thinkingLevel"):
                            effort = entry["thinkingLevel"]
                        if model is None:
                            if t == "message":
                                msg = entry.get("message") or {}
                                if msg.get("role") == "assistant" and msg.get("model"):
                                    p = msg.get("provider") or ""
                                    m = msg["model"]
                                    model = (p + "/" + m) if (p and "/" not in m) else m
                            elif t == "model_change" and entry.get("modelId"):
                                p = entry.get("provider") or ""
                                m = entry["modelId"]
                                model = (p + "/" + m) if (p and "/" not in m) else m
                        if model and effort:
                            return model, effort
                    if model or size <= length:
                        break
            if model:
                return model, effort

    out = {}
    for key in sys.argv[1:]:
        agent, cid = key.split(":", 1)
        try:
            use = {"claude": claude, "codex": codex, "agy": agy, "opencode": opencode, "pi": pi}[agent](cid)
        except Exception:
            use = None
        if use:
            out[key] = {"model": use[0], "effort": use[1]}
    print(json.dumps(out))
    """#
}

import AppKit
import TerminalCore

/// Live agent metadata is applied before a single synchronous workspace checkpoint.
extension WorkspaceController {
    func updateProgram(_ program: TerminalProgramStatus?, title: String?,
                       for pane: WorkspacePane, in run: WorkspaceSession) {
        guard !isShuttingDown, pane.state == .running, runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
        if run.connection != nil, program != nil {
            pane.remoteConnected = true
            pane.remoteReconnectAttempt = 0
        }
        let statusChanged = pane.program != program
        let previousThreadID = pane.codexThreadID
        let previousPrefix = pane.codexThreadPrefix
        let previousAgyID = pane.agyConversationID
        let previousAgent = pane.program.flatMap { SessionAgent(application: $0.application) }
        let currentAgent = program.flatMap { SessionAgent(application: $0.application) }
        pane.program = program
        if statusChanged {
            pane.programStateChangedAt = program != nil ? Date() : nil
        }
        if currentAgent != .codex {
            pane.codexThreadID = nil
            pane.codexThreadPrefix = nil
        }
        if currentAgent != .claude {
            pane.claudeSessionID = nil
        }
        if currentAgent != .agy {
            pane.agyConversationID = nil
            pane.agyTitleIsFinal = false
        }
        let titleChanged = title.map { updateConversationTitle($0, for: pane, in: run) } ?? false
        if run.connection == nil {
            sampleForegroundIdentity(for: pane, agent: currentAgent, titleChanged: titleChanged)
        }
        let metadataChanged = run.refreshAgentMetadata()
        if let pending = pane.resumeConversation {
            let confirmed: Bool
            switch pending.agent {
            case .codex: confirmed = currentAgent == .codex && pane.codexThreadID != nil
            case .claude: confirmed = currentAgent == .claude && pane.claudeSessionID != nil
            case .agy: confirmed = currentAgent == .agy && pane.agyConversationID != nil
            case .opencode, .pi: confirmed = currentAgent == pending.agent
            }
            let leftAgent = (previousAgent == pending.agent && currentAgent != pending.agent)
                || (currentAgent != nil && currentAgent != pending.agent)
            if confirmed || leftAgent {
                pane.resumeConversation = nil
            }
        }
        let mayHaveNewTitle = statusChanged && (program?.state == .working || program?.state == .done)
        let mayHaveNewAgyTitle = statusChanged && (program?.state == .working || program?.state == .done || program?.state == .idle)
        if let prefix = pane.codexThreadPrefix, pane.codexThreadID == nil,
           prefix != previousPrefix || mayHaveNewTitle {
            loadCodexIdentity(prefix, for: pane, in: run)
        }
        if let id = pane.codexThreadID, id != previousThreadID || (pane.conversationTitle == nil && mayHaveNewTitle) {
            loadCodexTitle(id, for: pane, in: run)
        }
        if run.connection == nil, currentAgent == .agy {
            let agyID = pane.agyConversationID ?? (pane.resumeConversation?.agent == .agy ? pane.resumeConversation?.id : nil)
            if let agyID,
               agyID != previousAgyID || (!pane.agyTitleIsFinal && (pane.conversationTitle == nil || mayHaveNewAgyTitle)) {
                loadAgyTitle(agyID, for: pane, in: run)
            }
        }
        scheduleIdentityProbeIfNeeded(for: pane, in: run, agent: currentAgent, state: program?.state)
        if statusChanged || titleChanged || metadataChanged {
            sidebar.refresh(run.record)
            refreshSidebarAgents()
        }
        // Capture this event once. The changed pane's foreground identity was sampled above;
        // resampling every pane here would repeat process inspection and disk writes.
        persistTerminalState(run, metadataChanged: titleChanged || metadataChanged, inspectForeground: false)
    }

    @discardableResult
    private func sampleForegroundIdentity(for pane: WorkspacePane, agent: SessionAgent?, titleChanged: Bool) -> Bool {
        switch agent {
        case .codex:
            // Some Codex titles omit the UUID. The foreground job's open rollout
            // identifies this pane's conversation without choosing another session.
            if let id = CodexProcessIdentity.thread(in: pane.terminal.foregroundFilePaths), pane.codexThreadID != id {
                if !titleChanged { pane.conversationTitle = nil }
                pane.codexThreadID = id
                pane.codexThreadPrefix = nil
                return true
            }
        case .claude:
            if let id = claudeIdentity.sessionID(forForegroundPIDs: pane.terminal.foregroundProcessIDs),
               pane.claudeSessionID != id {
                pane.claudeSessionID = id
                return true
            }
        case .agy:
            if let id = AgyProcessIdentity.conversation(in: pane.terminal.foregroundFilePaths),
               pane.agyConversationID != id {
                if !titleChanged { pane.conversationTitle = nil }
                pane.agyConversationID = id
                pane.agyTitleIsFinal = false
                return true
            }
        case .opencode, .pi, nil:
            break
        }
        return false
    }

    private func scheduleIdentityProbeIfNeeded(for pane: WorkspacePane, in run: WorkspaceSession,
                                               agent: SessionAgent?, state: TerminalProgramStatus.State?) {
        guard run.connection == nil, let agent,
              state == .working || state == .done || state == .idle else {
            pane.cancelIdentityProbe()
            return
        }
        let needsProbe: Bool
        switch agent {
        case .codex: needsProbe = pane.codexThreadID == nil && pane.codexThreadPrefix == nil
        case .claude: needsProbe = pane.claudeSessionID == nil
        case .agy: needsProbe = pane.agyConversationID == nil || !pane.agyTitleIsFinal
        case .opencode, .pi: needsProbe = false
        }
        guard needsProbe else {
            pane.cancelIdentityProbe()
            return
        }
        pane.cancelIdentityProbe()
        let work = DispatchWorkItem { [weak self, weak pane, weak run] in
            guard let self, let pane, let run, !isShuttingDown,
                  runs[run.record.id] === run, run.panes[pane.id] === pane,
                  pane.state == .running, run.connection == nil else { return }
            pane.identityProbeWork = nil
            let liveAgent = pane.program.flatMap { SessionAgent(application: $0.application) }
            guard liveAgent == agent else { return }
            let changed = sampleForegroundIdentity(for: pane, agent: liveAgent, titleChanged: false)
            if changed {
                if pane.resumeConversation?.agent == liveAgent {
                    pane.resumeConversation = nil
                }
                if liveAgent == .codex, let id = pane.codexThreadID {
                    loadCodexTitle(id, for: pane, in: run)
                }
                persistTerminalState(run, inspectForeground: false)
            }
            if liveAgent == .agy,
               let id = pane.agyConversationID ?? (pane.resumeConversation?.agent == .agy ? pane.resumeConversation?.id : nil),
               changed || !pane.agyTitleIsFinal {
                loadAgyTitle(id, for: pane, in: run)
            }
        }
        pane.identityProbeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func updateConversationTitle(_ title: String, for pane: WorkspacePane, in run: WorkspaceSession) -> Bool {
        let conversation: String?
        switch pane.program?.application {
        case "codex":
            switch CodexTerminalTitle.conversation(in: title, projectNames: run.codexProjectNames) {
            case .name(let name):
                conversation = name
            case .thread(let id):
                pane.codexThreadPrefix = nil
                if pane.codexThreadID != id { pane.conversationTitle = nil }
                pane.codexThreadID = id
                return false
            case .threadPrefix(let prefix):
                pane.codexThreadPrefix = prefix
                if pane.codexThreadID?.uuidString.lowercased().hasPrefix(prefix) != true {
                    pane.codexThreadID = nil
                }
                return false
            case nil:
                if title == "codex" { pane.codexThreadID = nil; pane.codexThreadPrefix = nil }
                return false
            }
        case "claude", "claude-code":
            conversation = ClaudeCodeIntegration.conversation(in: title, reportedStatus: true)
        default: conversation = nil
        }
        guard let conversation else { return false }
        return setConversationTitle(conversation, for: pane, in: run)
    }

    private func loadCodexTitle(_ id: UUID, for pane: WorkspacePane, in run: WorkspaceSession) {
        let store = codexTitles
        codexTitleQueue.async { [weak self, weak pane, weak run] in
            let title: String?
            if let connection = run?.connection {
                if RemoteExecution.isWindows(connection) {
                    title = nil
                } else {
                    let script = """
                    import json, os, sys
                    path = os.path.join(os.environ.get('CODEX_HOME', os.path.expanduser('~/.codex')), 'session_index.jsonl')
                    title = ''
                    if os.path.isfile(path):
                        for line in open(path):
                            try: row = json.loads(line)
                            except ValueError: continue
                            if row.get('id') == sys.argv[1]: title = row.get('thread_name', '')
                    print(title)
                    """
                    title = (try? RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", script, id.uuidString.lowercased()])))
                        .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            } else { title = store.title(for: id) }
            guard let title, !title.isEmpty else { return }
            DispatchQueue.main.async { [weak self, weak pane, weak run] in
                guard let self, let pane, let run, !isShuttingDown, pane.codexThreadID == id, pane.state == .running,
                      pane.program?.application == "codex",
                      runs[run.record.id] === run, run.panes[pane.id] === pane,
                      setConversationTitle(title, for: pane, in: run) else { return }
                persistTerminalState(run, metadataChanged: true, inspectForeground: false)
                sidebar.refresh(run.record)
                refreshSidebarAgents()
            }
        }
    }

    private func loadCodexIdentity(_ prefix: String, for pane: WorkspacePane, in run: WorkspaceSession) {
        let titles = codexTitles
        codexTitleQueue.async { [weak self, weak pane, weak run] in
            let id = titles.thread(matching: prefix)
            DispatchQueue.main.async { [weak self] in
                guard let self, let pane, let run, let id, !isShuttingDown,
                      runs[run.record.id] === run, run.panes[pane.id] === pane,
                      pane.state == .running, pane.program?.application == "codex",
                      pane.codexThreadPrefix == prefix else { return }
                pane.codexThreadID = id
                pane.resumeCodexThreadID = nil
                persistTerminalState(run, inspectForeground: false)
                loadCodexTitle(id, for: pane, in: run)
            }
        }
    }

    private func loadAgyTitle(_ id: UUID, for pane: WorkspacePane, in run: WorkspaceSession) {
        let store = agyTitles
        codexTitleQueue.async { [weak self, weak pane, weak run] in
            guard let result = store.title(for: id) else { return }
            DispatchQueue.main.async { [weak self, weak pane, weak run] in
                guard let self, let pane, let run, !isShuttingDown,
                      pane.state == .running,
                      pane.program?.application == "antigravity",
                      pane.agyConversationID == id || pane.resumeConversation == SavedAgentConversation(agent: .agy, id: id),
                      runs[run.record.id] === run, run.panes[pane.id] === pane else { return }
                pane.agyTitleIsFinal = result.isFinal
                guard setConversationTitle(result.text, for: pane, in: run) else { return }
                persistTerminalState(run, metadataChanged: true, inspectForeground: false)
                sidebar.refresh(run.record)
                refreshSidebarAgents()
            }
        }
    }

    private func setConversationTitle(_ conversation: String, for pane: WorkspacePane, in run: WorkspaceSession) -> Bool {
        guard pane.conversationTitle != conversation else { return false }
        pane.conversationTitle = conversation
        run.record.conversationTitle = conversation
        return true
    }
}

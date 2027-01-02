import AgentsCore
import AppKit
import Foundation

// MARK: - Transparent CTO Context Compaction & Thread Rotation

extension ChatableView {
    /// Current model hint for the given agent, used to resolve its context window.
    func effectiveModelHint(for agent: SessionAgent) -> String? {
        state.modelOverride(for: agent) ?? configSnapshots[agent]?.configuredModel
    }

    /// Evaluates whether the active CTO thread's real context load has reached the effective threshold.
    public func ctoCompactionEvaluation(for agent: SessionAgent? = nil) -> CTOContextCompaction.Evaluation {
        let targetAgent = agent ?? state.agent
        return CTOContextCompaction.evaluate(
            usage: transcript.usage(for: targetAgent),
            agent: targetAgent,
            modelHint: effectiveModelHint(for: targetAgent),
            configuredThreshold: state.autoCompactThresholdTokens
        )
    }

    func shouldAutoCompactCTO(for agent: SessionAgent) -> Bool {
        guard state.mode == .cto,
              !isCompactingContext,
              state.conversationID(for: agent) != nil else {
            return false
        }
        return ctoCompactionEvaluation(for: agent).shouldCompact
    }

    /// Runs a manual `/compact` rotation (same transparent thread rotation as automatic compaction).
    public func compactCTOContext(focus: String? = nil) {
        guard state.mode == .cto else { return }
        if isRunning || isCompactingContext {
            let cmd = (focus?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty).map { "/compact \($0)" } ?? "/compact"
            enqueuePrompt(text: cmd, attachments: [])
            return
        }
        startCTOContextCompaction(agent: state.agent, focus: focus)
    }

    func startCTOContextCompaction(agent: SessionAgent, focus: String?) {
        guard state.mode == .cto, !isRunning, !isCompactingContext else { return }

        let existingConversationID = state.conversationID(for: agent)
        let previousTokens = CTOContextCompaction.contextLoadTokens(from: transcript.usage(for: agent))
        let hasConversationalMessages = transcript.messages.contains { $0.role == .user || $0.role == .assistant }

        guard existingConversationID != nil || hasConversationalMessages || previousTokens > 0 else {
            drainPostCompactionQueues()
            return
        }

        let token = UUID()
        isCompactingContext = true
        activeCompactionToken = token
        updateLiveStatus()
        updateComposerControls()

        guard let existingConversationID else {
            finishCTOContextCompaction(
                token: token,
                agent: agent,
                rawSummary: nil,
                focus: focus,
                previousContextTokens: previousTokens
            )
            return
        }

        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, self.activeCompactionToken == token else { return }
            let handle = self.activeCompactionHandle
            self.activeCompactionHandle = nil
            handle?.cancel()
            self.finishCTOContextCompaction(
                token: token,
                agent: agent,
                rawSummary: nil,
                focus: focus,
                previousContextTokens: previousTokens
            )
        }
        compactionTimeoutWork = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, ctoCompactionSummaryTimeout), execute: timeoutWork)

        let request = ChatableTurnRequest(
            agent: agent,
            prompt: CTOContextCompaction.summarizationPrompt(focus: focus),
            conversationID: existingConversationID,
            directory: state.directory,
            connection: connection,
            model: state.modelOverride(for: agent),
            effort: state.effortOverride(for: agent),
            extraEnvironment: buildExtraEnvironment()
        )

        activeCompactionHandle = agentClient.runTurn(
            request,
            onUpdate: { _ in
                // Deliberately silent: never pollutes the chat timeline, usage, or voice output.
            },
            onComplete: { [weak self] outcome in
                DispatchQueue.main.async {
                    guard let self, self.activeCompactionToken == token else { return }
                    let summaryText: String?
                    switch outcome {
                    case .success(let result):
                        summaryText = result.responseText
                    case .failure, .cancelled:
                        summaryText = nil
                    }
                    self.finishCTOContextCompaction(
                        token: token,
                        agent: agent,
                        rawSummary: summaryText,
                        focus: focus,
                        previousContextTokens: previousTokens
                    )
                }
            }
        )
    }

    func finishCTOContextCompaction(
        token: UUID,
        agent: SessionAgent,
        rawSummary: String?,
        focus: String?,
        previousContextTokens: Int
    ) {
        guard activeCompactionToken == token else { return }
        activeCompactionToken = nil
        compactionTimeoutWork?.cancel()
        compactionTimeoutWork = nil
        activeCompactionHandle = nil
        isCompactingContext = false

        let handoff = CTOContextCompaction.makeHandoff(
            summary: rawSummary,
            messages: transcript.messages,
            workers: ctoManager?.workers ?? transcript.ctoWorkers ?? [],
            focus: focus,
            previousContextTokens: previousContextTokens
        )

        // Reset the CLI thread ID for this agent so the very next turn starts on a fresh CLI session.
        state.setConversationID(nil, for: agent)
        ctoSystemPromptSentForAgents.remove(agent)

        // Clear active thread context load while keeping all messages, history, and workers intact.
        transcript.clearUsage(for: agent)
        transcript.pendingCompactionHandoff = handoff
        transcript.messages.append(ChatableMessage(
            role: .system,
            agent: nil,
            text: CTOContextCompaction.separatorText(previousContextTokens: previousContextTokens)
        ))

        saveTranscript()
        archiveCurrentConversation()
        onStateChanged?(state)
        refreshUsageIndicator()
        rebuildTranscript()
        updateComposerControls()

        drainPostCompactionQueues()
    }

    func cancelCTOContextCompaction() {
        guard isCompactingContext || activeCompactionHandle != nil || compactionTimeoutWork != nil else { return }
        activeCompactionToken = nil
        compactionTimeoutWork?.cancel()
        compactionTimeoutWork = nil
        let handle = activeCompactionHandle
        activeCompactionHandle = nil
        isCompactingContext = false
        handle?.cancel()
        updateLiveStatus()
        updateComposerControls()
    }

    func drainPostCompactionQueues() {
        guard !isRunning, !isCompactingContext else { return }
        if !queuedPrompts.isEmpty {
            let next = queuedPrompts.removeFirst()
            rebuildQueueStrip()
            submit(prompt: next.text, attachments: next.attachments, showsEnd: false)
        } else if state.mode == .cto, !pendingCTOWorkerCompletions.isEmpty {
            dispatchPendingCTOWorkerCompletions()
        }
    }
}

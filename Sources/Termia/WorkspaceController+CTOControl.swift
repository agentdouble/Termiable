import AppKit
import AppUI
import ChatableModule
import Foundation
import MimpliControlCore
import SpacesModule

extension WorkspaceController {
    func resolveRemoteCTOTab(args: [String: Any]) throws -> (UUID, ChatableView) {
        if let tabID = controlID(args, "tab_id") {
            let chatView: ChatableView
            if let existing = chatableViews[tabID] {
                chatView = existing
            } else if tabID == document.cto?.conversation.id {
                chatView = ctoChatView()
            } else if let record = (document.sessions + document.projects.flatMap(\.sessions)).first(where: {
                $0.chatableTabs?.contains(where: { $0.id == tabID }) == true
            }), let run = runs[record.id],
               let tab = record.chatableTabs?.first(where: { $0.id == tabID }) {
                chatView = chatableView(for: tab, in: run)
            } else {
                throw ControlFailure("Unknown or closed CTO tab ID. Refresh mimpli_state.")
            }
            guard chatView.state.mode == .cto else {
                throw ControlFailure("Tab \(tabID.uuidString) is not a CTO orchestrator tab.")
            }
            return (tabID, chatView)
        }
        let view = ctoChatView()
        return (view.state.id, view)
    }

    func controlCTOState(args: [String: Any]) throws -> [String: Any] {
        let (tabID, chatView) = try resolveRemoteCTOTab(args: args)
        let limit = max(1, min(200, (args["limit"] as? Int) ?? 80))
        let formatter = ISO8601DateFormatter()
        let workers = chatView.ctoListWorkers()
        let streamingID = chatView.liveStreamingMessageID
        let streamingText = chatView.liveStreamingText
        let streamingActivities = chatView.liveStreamingActivities

        let slice = Array(chatView.transcript.messages.suffix(limit))
        let messages: [[String: Any]] = slice.map { message in
            let isStreaming = (streamingID == message.id)
            let rawText = isStreaming && !streamingText.isEmpty ? streamingText : message.text
            let cleanedText = message.role == .user
                ? rawText
                : KanbanMarkdownRenderer.strippingInternalGoalComments(from: rawText)
            let text = Self.truncatedRemoteText(cleanedText, limit: 24_000)
            let activities = isStreaming && !streamingActivities.isEmpty ? streamingActivities : message.activities
            var entry: [String: Any] = [
                "id": message.id.uuidString,
                "role": message.role.rawValue,
                "text": text,
                "activities": Array(activities.suffix(20)),
                "created_at": formatter.string(from: message.createdAt),
                "is_streaming": isStreaming,
            ]
            if let agent = message.agent {
                entry["agent"] = agent.rawValue
            }
            if let error = message.error, !error.isEmpty {
                entry["error"] = error
            }
            if let workerID = message.workerID {
                entry["worker_id"] = workerID.uuidString
            }
            if !message.attachments.isEmpty {
                entry["attachments"] = message.attachments.map { attachment in
                    [
                        "id": attachment.id.uuidString,
                        "filename": attachment.filename,
                        "path": attachment.localPath,
                    ]
                }
            }
            if !message.promptChoices.isEmpty {
                entry["prompt_choices"] = message.promptChoices.map { prompt -> [String: Any] in
                    var dict: [String: Any] = [
                        "options": prompt.options.map { option in
                            [
                                "label": option.label,
                                "value": option.value,
                                "recommended": option.isRecommended,
                            ] as [String: Any]
                        },
                    ]
                    if let question = prompt.question, !question.isEmpty {
                        dict["question"] = question
                    }
                    return dict
                }
            }
            return entry
        }

        let sections = ctoProjectSectionsPayload()
        let enabledCount = sections.reduce(0) { sum, section in
            let rows = (section["rows"] as? [[String: Any]]) ?? []
            return sum + rows.filter { ($0["enabled"] as? Bool) == true }.count
        }

        var result: [String: Any] = [
            "tab_id": tabID.uuidString,
            "title": chatView.state.tabTitle,
            "agent": chatView.state.agent.rawValue,
            "running": chatView.isRunning,
            "detailed_replies": chatView.state.ctoDetailedReplies,
            "kanban_mode": chatView.isKanbanModeEnabled,
            "queued_prompts": chatView.queuedPrompts.map { $0.text.isEmpty ? $0.previewText : $0.text },
            "accepts_images": true,
            "supports_tts": true,
            "enabled_projects_count": enabledCount,
            "active_workers_count": workers.filter { $0.lifecycle == .active }.count,
            "attention_workers_count": workers.filter { $0.lifecycle == .attention }.count,
            "closed_workers_count": workers.filter { $0.lifecycle == .closed }.count,
            "messages": messages,
            "workers": workers.map { $0.toControlDictionary(includeTranscript: false) },
            "project_sections": sections,
        ]
        if let model = chatView.state.modelOverride(for: chatView.state.agent) {
            result["model"] = model
        }
        if let effort = chatView.state.effortOverride(for: chatView.state.agent) {
            result["effort"] = effort
        }
        if let activity = chatView.liveStreamingActivity, !activity.isEmpty {
            result["streaming_activity"] = activity
        }
        return result
    }

    func controlCTOSend(args: [String: Any]) throws -> [String: Any] {
        let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let images = try CTORemoteImages.validatedURLs((args["image_paths"] as? [String]) ?? [])
        guard !prompt.isEmpty || !images.isEmpty else {
            throw ControlFailure("Le message CTO ne peut pas être vide.")
        }
        let (tabID, chatView) = try resolveRemoteCTOTab(args: args)
        let attachments: [ChatableImageAttachment]
        do {
            attachments = try chatView.storeAttachments(from: images)
        } catch {
            throw ControlFailure("Impossible d’enregistrer les images jointes : \(error.localizedDescription)")
        }
        // Always explicit: a remote message must not take the images waiting in the Mac composer.
        chatView.submit(prompt: prompt, attachments: attachments)
        return [
            "tab_id": tabID.uuidString,
            "accepted": true,
            "running": chatView.isRunning,
            "queued_count": chatView.queuedPrompts.count,
        ]
    }

    func controlCTOStop(args: [String: Any]) throws -> [String: Any] {
        let (tabID, chatView) = try resolveRemoteCTOTab(args: args)
        chatView.stopCurrentTurn()
        return [
            "tab_id": tabID.uuidString,
            "running": chatView.isRunning,
        ]
    }

    @MainActor func controlCTOTTS(args: [String: Any]) async throws -> [String: Any] {
        let rawText = (args["text"] as? String) ?? ""
        let (tabID, chatView) = try resolveRemoteCTOTab(args: args)
        let preferences = chatView.voiceEngine?.preferences ?? settings.ctoVoicePreferences
        let synthesizer = ctoRemoteTTSSynthesizer
        let synthesized = try await synthesizer(rawText, preferences)
        return [
            "tab_id": tabID.uuidString,
            "format": synthesized.format,
            "mime_type": synthesized.mimeType,
            "engine": synthesized.engine,
            "voice": synthesized.voice,
            "playback_rate": synthesized.playbackRate,
            "empty": synthesized.isEmpty,
            "data": synthesized.data.base64EncodedString(),
        ]
    }

    func controlCTOProjectToggle(args: [String: Any]) throws -> [String: Any] {
        guard canSave else {
            throw ControlFailure("This workspace is read-only.")
        }
        let (tabID, _) = try resolveRemoteCTOTab(args: args)
        _ = ctoChatView()
        let desiredEnabled = args["enabled"] as? Bool
        let targetID = controlID(args, "target_id")
        let requestedPath = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedConnectionID = controlID(args, "connection_id")

        if let targetID,
           let archivedProject = document.projects.first(where: { $0.id == targetID && $0.archivedAt != nil }) {
            if desiredEnabled == false {
                let sections = ctoProjectSectionsPayload()
                let enabledCount = ctoEnabledProjectsCount(in: sections)
                let machine = document.connection(withID: archivedProject.connectionID)?.name ?? MachinePresentation.localName
                return [
                    "tab_id": tabID.uuidString,
                    "target_id": archivedProject.id.uuidString,
                    "name": archivedProject.name,
                    "label": document.ctoTarget(for: archivedProject).label,
                    "path": archivedProject.path,
                    "machine": machine,
                    "connection_id": archivedProject.connectionID?.uuidString as Any? ?? NSNull(),
                    "is_local": archivedProject.connectionID == nil,
                    "enabled": false,
                    "archived": true,
                    "enabled_projects_count": enabledCount,
                    "project_sections": sections,
                ]
            }
            throw ControlFailure("Le projet « \(archivedProject.name) » est archivé. Restaure-le d’abord avec cto_project_archive (archived: false).")
        }

        let allRows = document.ctoSections.flatMap(\.rows)
        let resolvedTarget: CTOScopeTarget?
        if let targetID, let matched = allRows.first(where: { $0.target.id == targetID }) {
            resolvedTarget = matched.target
        } else if let requestedPath, !requestedPath.isEmpty {
            let probe = CTOScopeTarget(
                directory: requestedPath,
                connectionID: requestedConnectionID,
                connectionName: document.connection(withID: requestedConnectionID)?.name
            )
            if let matched = allRows.first(where: { $0.target.isSameFolder(as: probe) }) {
                resolvedTarget = matched.target
            } else {
                if let connID = requestedConnectionID, document.connection(withID: connID) == nil {
                    throw ControlFailure("Unknown SSH connection ID.")
                }
                resolvedTarget = probe
            }
        } else {
            resolvedTarget = nil
        }

        guard let target = resolvedTarget else {
            throw ControlFailure("Projet ou dossier CTO introuvable. Actualise l’état CTO.")
        }

        let currentlyEnabled = document.cto?.isEnabled(target) == true
        let nextEnabled = desiredEnabled ?? !currentlyEnabled
        if nextEnabled {
            detail.cto.sidebar.expandMachine(target.connectionID)
        }
        if nextEnabled != currentlyEnabled {
            toggleCTOFolder(target)
        }

        let sections = ctoProjectSectionsPayload()
        let enabledCount = ctoEnabledProjectsCount(in: sections)
        let machine = target.connectionName ?? MachinePresentation.localName

        return [
            "tab_id": tabID.uuidString,
            "target_id": target.id.uuidString,
            "name": target.nameWithoutMachine,
            "label": target.label,
            "path": target.directory,
            "machine": machine,
            "connection_id": target.connectionID?.uuidString as Any? ?? NSNull(),
            "is_local": target.connectionID == nil,
            "enabled": document.cto?.isEnabled(target) == true,
            "archived": false,
            "enabled_projects_count": enabledCount,
            "project_sections": sections,
        ]
    }

    func ctoEnabledProjectsCount(in sections: [[String: Any]]? = nil) -> Int {
        let source = sections ?? ctoProjectSectionsPayload()
        return source.reduce(0) { sum, section in
            let rows = (section["rows"] as? [[String: Any]]) ?? []
            return sum + rows.filter { ($0["enabled"] as? Bool) == true }.count
        }
    }

    func ctoProjectSectionsPayload() -> [[String: Any]] {
        document.ctoSections.map { section in
            [
                "connection_id": section.connectionID?.uuidString as Any? ?? NSNull(),
                "title": section.title,
                "is_local": section.connectionID == nil,
                "is_available": section.isAvailable,
                "rows": section.rows.map { row in
                    [
                        "target_id": row.target.id.uuidString,
                        "name": row.target.nameWithoutMachine,
                        "label": row.target.label,
                        "path": row.target.directory,
                        "connection_id": row.target.connectionID?.uuidString as Any? ?? NSNull(),
                        "connection_name": row.target.connectionName as Any? ?? NSNull(),
                        "enabled": row.isEnabled,
                        "is_project": row.isProject,
                    ] as [String: Any]
                },
            ]
        }
    }

    private static func truncatedRemoteText(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… [tronqué]"
    }
}

import ChatableModule
import Foundation
import MimpliControlCore

/// `mimpli call cto_memory_*`: the strategic memory CTO keeps for each enabled project.
extension WorkspaceController {
    func controlCTOMemory(_ tool: String, args: [String: Any]) async throws -> [String: Any] {
        let (tabID, chatView) = try resolveRemoteCTOTab(args: args)
        guard let memory = ctoStrategyMemory else { throw CTOStrategyError.memoryUnavailable }
        let target = try chatView.ctoStrategyTarget(id: controlID(args, "target_id"))
        let section = (args["section"] as? String).flatMap(CTOStrategySection.init(rawValue:))
        var result: [String: Any]
        if tool == "mimpli_cto_memory_read" {
            let note = try await controlBackground { try memory.read(target) }
            result = note.toControlDictionary(only: section, maxChars: (args["max_chars"] as? Int) ?? 4000)
        } else {
            guard let section else { throw ControlFailure("Missing section.") }
            let content = (args["content"] as? String) ?? ""
            let mode = (args["mode"] as? String).flatMap(CTOStrategyMemory.Mode.init(rawValue:)) ?? .append
            let revision = args["revision"] as? String
            let (note, changed) = try await controlBackground {
                try memory.update(target, section: section, content: content, mode: mode, revision: revision)
            }
            result = ["path": note.url.path, "section": section.rawValue, "changed": changed]
            if let revision = note.revision(of: section) { result["revision"] = revision }
            if changed { result["sync"] = memory.sync?.isAvailable == true ? "scheduled" : "unavailable" }
        }
        result["tab_id"] = tabID.uuidString
        result["target_id"] = target.id.uuidString
        result["project"] = target.label
        if let error = memory.sync?.lastError { result["sync_error"] = error }
        return result
    }
}

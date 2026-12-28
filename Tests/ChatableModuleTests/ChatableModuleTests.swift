import AgentsCore
import Foundation
import XCTest
@testable import ChatableModule

final class ChatableModuleTests: XCTestCase {
    func testChatableAgyStreamParserExtractsConversationTextAndToolActivity() {
        let initLine = Data(#"{"event":"init","conversation_id":"abc-123"}"#.utf8)
        XCTAssertEqual(ChatableAgyStreamEvent.parse(line: initLine), .initialized(conversationID: "abc-123"))

        let deltaLine = Data(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Bonjour","conversation_id":"abc-123"}}"#.utf8)
        XCTAssertEqual(ChatableAgyStreamEvent.parse(line: deltaLine), .textDelta("Bonjour", conversationID: "abc-123"))
    }

    func testChatableTabStateRoundTripsAndComputesDefaultTitle() throws {
        let state = ChatableTabState(directory: "/tmp/project", agent: .agy, title: "Migration modulaire")
        let encoded = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(ChatableTabState.self, from: encoded)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.tabTitle, "Migration modulaire")
    }

    func testAutocompleteDetectsSlashAndAtFileTriggers() {
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "/com", caretLocation: 4),
            .slash(query: "com", range: NSRange(location: 0, length: 4))
        )
        XCTAssertEqual(
            ChatableAutocompleteParser.activeTrigger(in: "Regarde @Package.sw", caretLocation: 19),
            .file(query: "Package.sw", range: NSRange(location: 8, length: 11))
        )
    }

    func testOrchestratorIsToldNotToDiscloseWorkerAgentModelOrEffort() {
        let rule = CTOPromptBuilder.workerDisclosureRule
        XCTAssertTrue(rule.contains("quel agent, quel modèle ni quel niveau d’effort"))
        XCTAssertTrue(rule.contains("l’interface l’affiche déjà sur la carte du worker"))
        XCTAssertTrue(rule.contains("explicitement"))

        for remote in [false, true] {
            let full = CTOPromptBuilder.systemInstructions(
                tabID: UUID(), rootDirectory: "/tmp", projects: [], workers: [], isRemoteSSH: remote
            )
            XCTAssertTrue(full.contains("10. \(rule)"), "Full CTO instructions must carry the disclosure rule (remote: \(remote))")

            let wrapped = CTOPromptBuilder.wrapUserPrompt(
                "Bonjour", tabID: UUID(), rootDirectory: "/tmp", projects: [], workers: [],
                isRemoteSSH: remote, includeFullSystemInstructions: false
            )
            XCTAssertTrue(wrapped.contains(rule), "Follow-up turns must carry the disclosure rule (remote: \(remote))")
            XCTAssertTrue(wrapped.hasSuffix("[Message utilisateur]\nBonjour"))
        }
    }
}

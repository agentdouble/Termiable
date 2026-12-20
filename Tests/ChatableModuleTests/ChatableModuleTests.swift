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
}

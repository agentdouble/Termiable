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

    func testCTODetailedRepliesDefaultsToFalseAndPersistsBackwardsCompatibly() throws {
        let fresh = ChatableTabState(directory: "/tmp/project", agent: .agy, mode: .cto)
        XCTAssertFalse(fresh.ctoDetailedReplies)

        let legacyJSON = #"{"id":"22222222-2222-2222-2222-222222222222","directory":"/tmp/project","agent":"claude","mode":"cto"}"#
        let decodedLegacy = try JSONDecoder().decode(ChatableTabState.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedLegacy.ctoDetailedReplies)

        var detailed = fresh
        detailed.ctoDetailedReplies = true
        let encoded = try JSONEncoder().encode(detailed)
        let roundTripped = try JSONDecoder().decode(ChatableTabState.self, from: encoded)
        XCTAssertTrue(roundTripped.ctoDetailedReplies)
    }

    func testCTOPromptBuilderHandlesAllFourCombinationsOfDetailedAndVoiceModes() {
        let tabID = UUID()
        let worker = CTOWorkerRecord(
            name: "app · fix",
            agent: .claude,
            relativePath: "app",
            directory: "/tmp/app",
            status: .done,
            lastSummary: "Correctif appliqué et tests verts."
        )

        func prompts(detailed: Bool, voice: Bool) -> [String] {
            [
                CTOPromptBuilder.wrapUserPrompt(
                    "Explique la suite",
                    tabID: tabID,
                    rootDirectory: "/tmp",
                    projects: [],
                    workers: [],
                    isRemoteSSH: false,
                    includeFullSystemInstructions: true,
                    voiceMode: voice,
                    detailedReplies: detailed
                ),
                CTOPromptBuilder.wrapUserPrompt(
                    "Et ensuite ?",
                    tabID: tabID,
                    rootDirectory: "/tmp",
                    projects: [],
                    workers: [],
                    isRemoteSSH: false,
                    includeFullSystemInstructions: false,
                    voiceMode: voice,
                    detailedReplies: detailed
                ),
                CTOPromptBuilder.workerCompletionPrompt(
                    completedWorkers: [worker],
                    allWorkers: [worker],
                    tabID: tabID,
                    voiceMode: voice,
                    detailedReplies: detailed
                ),
            ]
        }

        // 1. Detailed OFF (default), Voice OFF -> short directive, preserves numbered options, no voice rules
        for prompt in prompts(detailed: false, voice: false) {
            XCTAssertTrue(prompt.contains("[Réponse courte]"))
            XCTAssertTrue(prompt.contains("1 à 3 phrases"))
            XCTAssertTrue(prompt.contains("options numérotées"))
            XCTAssertFalse(prompt.contains("[Mode Vocal actif]"))
            XCTAssertFalse(prompt.contains("[Réponse détaillée active]"))
        }

        // 2. Detailed OFF (default), Voice ON -> short directive + oral rules
        for prompt in prompts(detailed: false, voice: true) {
            XCTAssertTrue(prompt.contains("[Réponse courte]"))
            XCTAssertTrue(prompt.contains("1 à 3 phrases"))
            XCTAssertTrue(prompt.contains("[Mode Vocal actif]"))
            XCTAssertTrue(prompt.contains("sans markdown lourd"))
            XCTAssertTrue(prompt.contains("chemin de fichier, un identifiant ou un hash"))
            XCTAssertTrue(prompt.contains("dictée"))
            XCTAssertFalse(prompt.contains("[Réponse détaillée active]"))
        }

        // 3. Detailed ON, Voice OFF -> no length cap, no short limit, no voice rules
        for prompt in prompts(detailed: true, voice: false) {
            XCTAssertTrue(prompt.contains("[Réponse détaillée active]"))
            XCTAssertTrue(prompt.contains("aucune limite de longueur"))
            XCTAssertFalse(prompt.contains("[Réponse courte]"))
            XCTAssertFalse(prompt.contains("1 à 3 phrases"))
            XCTAssertFalse(prompt.contains("1 à 2 phrases"))
            XCTAssertFalse(prompt.contains("[Mode Vocal actif]"))
        }

        // 4. Detailed ON, Voice ON -> oral rules kept, no length cap / no 1-3 sentence limit
        for prompt in prompts(detailed: true, voice: true) {
            XCTAssertTrue(prompt.contains("[Réponse détaillée active]"))
            XCTAssertTrue(prompt.contains("aucune limite de longueur"))
            XCTAssertTrue(prompt.contains("[Mode Vocal actif]"))
            XCTAssertTrue(prompt.contains("sans markdown lourd"))
            XCTAssertTrue(prompt.contains("chemin de fichier, un identifiant ou un hash"))
            XCTAssertTrue(prompt.contains("dictée"))
            XCTAssertFalse(prompt.contains("[Réponse courte]"))
            XCTAssertFalse(prompt.contains("1 à 3 phrases"))
            XCTAssertFalse(prompt.contains("1 à 2 phrases"))
        }
    }
}

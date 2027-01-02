import XCTest
@testable import ChatableModule

final class CTOExecutivePromptTests: XCTestCase {
    private let tab = UUID()
    private let index = CTOStrategyIndex(entries: [.init(label: "termia", updated: "2027-01-02", sections: [.roadmap, .blockers])])

    private func full(remote: Bool = false, index: CTOStrategyIndex? = nil) -> String {
        CTOPromptBuilder.systemInstructions(tabID: tab, rootDirectory: "/tmp", projects: [], projectsOnly: true, workers: [],
                                            isRemoteSSH: remote, strategyIndex: index)
    }

    private func followUp(remote: Bool = false, index: CTOStrategyIndex? = nil) -> String {
        CTOPromptBuilder.wrapUserPrompt("Suite", tabID: tab, rootDirectory: "/tmp", projects: [], projectsOnly: true, workers: [],
                                        isRemoteSSH: remote, includeFullSystemInstructions: false, strategyIndex: index)
    }

    func testInstructionsForbidMicromanagementAndImposeTheDelegationContract() {
        for remote in [false, true] {
            let prompt = full(remote: remote)
            XCTAssertTrue(prompt.contains("[Rôle C-level]"))
            XCTAssertTrue(prompt.contains("Avant de déléguer une tâche de développement, n’explore pas le code et ne rédige pas de plan technique détaillé"))
            for directAction in ["lancer une application ou une commande simple", "piloter l’écran", "faire le point",
                                 "coup d’œil ciblé et rapide", "recherche large ou une modification est nécessaire, délègue"] {
                XCTAssertTrue(prompt.contains(directAction), directAction)
            }
            // Nothing else in the prompt may take the quick actions back.
            XCTAssertFalse(prompt.contains("Seule vérification"))
            XCTAssertFalse(prompt.contains("Délègue toute exploration"))
            for heading in ["**Objectif**", "**Contraintes**", "**Critères d’acceptation**", "**Preuve cliquable**"] {
                XCTAssertTrue(prompt.contains(heading), heading)
            }
            XCTAssertTrue(prompt.contains(#""prompt":"Objectif : ...\nContraintes : ...\nCritères d’acceptation : ...\nPreuve cliquable : ...""#))
            XCTAssertFalse(prompt.contains("Instructions complètes..."))
            XCTAssertTrue(followUp(remote: remote).contains("traite toi-même les actions rapides et les questions ciblées"))
            XCTAssertTrue(followUp(remote: remote).contains("Objectif / Contraintes / Critères d’acceptation / Preuve cliquable"))
        }
    }

    func testSpawnExampleIsValidJSONForTheShell() throws {
        let line = try XCTUnwrap(full().components(separatedBy: "\n").first { $0.contains("mimpli call cto_worker_spawn '") })
        let json = try XCTUnwrap(line.components(separatedBy: "'").dropFirst().first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual((object["prompt"] as? String)?.components(separatedBy: "\n").count, 4)
    }

    func testMemoryToolsAreDocumentedOnlyWhenTheVaultIsReachable() {
        let prompt = full(index: index)
        XCTAssertTrue(prompt.contains("mimpli call cto_memory_read '{\"tab_id\":\"\(tab.uuidString)\""))
        XCTAssertTrue(prompt.contains("mimpli call cto_memory_update '{\"tab_id\":\"\(tab.uuidString)\""))
        for section in CTOStrategySection.allCases { XCTAssertTrue(prompt.contains("`\(section.rawValue)`")) }
        XCTAssertTrue(prompt.contains("après chaque décision validée par l’utilisateur et après chaque fin de worker significative"))
        XCTAssertTrue(prompt.contains("termia (à jour au 2027-01-02 ; roadmap, blockers)"))
        XCTAssertTrue(followUp(index: index).contains("termia (à jour au 2027-01-02 ; roadmap, blockers)"))

        for prompt in [full(), followUp(), full(remote: true, index: index), followUp(remote: true, index: index)] {
            XCTAssertFalse(prompt.contains("cto_memory_"))
        }
        XCTAssertTrue(full(index: .init(entries: [])).contains("la première entrée la crée"))
    }

    func testCompletionAsksForCriteriaReviewAndMemoryUpdate() {
        func completion(_ hasMemory: Bool) -> String {
            CTOPromptBuilder.workerCompletionPrompt(completedWorkers: [], allWorkers: [], tabID: tab, hasStrategyMemory: hasMemory)
        }
        XCTAssertTrue(completion(true).contains("critères d’acceptation"))
        XCTAssertTrue(completion(true).contains("cto_memory_update"))
        XCTAssertFalse(completion(false).contains("cto_memory_update"))
    }
}

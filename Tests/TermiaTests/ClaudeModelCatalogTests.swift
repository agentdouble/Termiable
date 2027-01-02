import AgentsCore
import AppKit
import XCTest
@testable import ChatableModule

final class ClaudeModelCatalogTests: XCTestCase {
    /// Shape of `~/.claude/cache/model-catalog/<account>-cc.json`.
    static let catalog = #"""
    {"version":"2","catalog":{"surface":"cc","config":{"id":"cc","models":[
      {"id":"claude-opus-5-6","name":"Opus 5.6","section":"main","thinking":{"type":"effort","effort_options":[{"id":"low"},{"id":"medium"},{"id":"high"},{"id":"xhigh"},{"id":"max"}]}},
      {"id":"claude-opus-4-6","name":"Opus 4.6","section":"overflow","thinking":{"type":"effort","effort_options":[{"id":"low"},{"id":"medium"},{"id":"high"},{"id":"max"}]}},
      {"id":"claude-haiku-4-5-20251001","name":"Haiku 4.5","section":"overflow","thinking":{"type":"none"}},
      {"id":"claude-sonnet-4-6","name":"Sonnet 4.6","section":"deprecated","disabled":true},
      {"id":"claude-locked-1","name":"Locked","section":"main","disabled":true}
    ]}}}
    """#

    private let exactIDs = ["claude-opus-5-6", "claude-opus-4-6", "claude-haiku-4-5-20251001", "claude-sonnet-4-6"]

    private func makeHome(settings: String? = nil, catalogs: [(name: String, text: String, age: TimeInterval)] = []) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("claude-catalog-\(UUID())")
        let folder = home.appendingPathComponent(ClaudeModelCatalog.directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        if let settings {
            try settings.write(to: home.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        }
        for file in catalogs {
            let url = folder.appendingPathComponent(file.name)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -file.age)], ofItemAtPath: url.path)
        }
        return home
    }

    private func claude(_ home: URL) -> ChatableAgentConfigSnapshot {
        ChatableAgentConfigResolver.loadLocal(for: .claude, home: home)
    }

    func testCatalogListsExactModelsWithTheirEfforts() {
        let models = ClaudeModelCatalog.parse(Data(Self.catalog.utf8))
        XCTAssertEqual(models.map(\.id), exactIDs, "A disabled model is only kept when retired")
        XCTAssertEqual(models.map(\.label), ["Opus 5.6", "Opus 4.6", "Haiku 4.5", "Sonnet 4.6 (obsolète)"])
        XCTAssertEqual(models.map(\.efforts), [["low", "medium", "high", "xhigh", "max"], ["low", "medium", "high", "max"], [], nil])
        XCTAssertEqual(ClaudeModelCatalog.parse(Data("{}".utf8)), [])
    }

    func testAliasesComeFirstThenTheNewestClaudeCodeCatalog() throws {
        let other = Self.catalog.replacingOccurrences(of: "claude-opus-5-6", with: "claude-ancien")
        let home = try makeHome(catalogs: [
            ("a-cc.json", other, 3_600),
            ("b-cc.json", Self.catalog, 60),
            ("b-cc.badges.json", "{}", 0),
            ("b-ccd.json", other, 0),
        ])
        XCTAssertEqual(claude(home).availableModels.map(\.id), ["opus", "sonnet", "haiku", "fable"] + exactIDs)
    }

    func testKnownModelsStandInWithoutACatalogAndAConfiguredOneIsKept() throws {
        let ids = claude(try makeHome(settings: #"{"model":"claude-maison-9"}"#)).availableModels.map(\.id)
        XCTAssertEqual(ids.first, "claude-maison-9")
        XCTAssertEqual(ids.dropFirst().map { $0 }, (ClaudeModelCatalog.aliases + ClaudeModelCatalog.builtIn).map(\.id))
        XCTAssertTrue(ids.contains("claude-opus-4-6"))
    }

    func testAnExactModelReachesTheCommandLineWithTheEffortsItAccepts() throws {
        let snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [.claude: claude(try makeHome(catalogs: [("a-cc.json", Self.catalog, 0)]))]
        func resolve(_ model: String, _ effort: String) -> CTOWorkerLaunch {
            CTOWorkerSettings().resolve(requestedAgent: .claude, requestedModel: model, requestedEffort: effort, orchestrator: .claude, snapshots: snapshots)
        }
        let launch = resolve("claude-opus-4-6", "max")
        XCTAssertEqual(launch, CTOWorkerLaunch(agent: .claude, model: "claude-opus-4-6", effort: "max"))
        let arguments = ChatableCLIClient.localArguments(for: ChatableTurnRequest(
            agent: .claude, prompt: "Hi", conversationID: nil, directory: "/tmp", connection: nil, model: launch.model, effort: launch.effort
        )).arguments
        XCTAssertEqual(arguments.firstIndex(of: "--model").map { arguments[$0 + 1] }, "claude-opus-4-6")
        XCTAssertEqual(arguments.firstIndex(of: "--effort").map { arguments[$0 + 1] }, "max")

        XCTAssertNil(resolve("claude-opus-4-6", "xhigh").effort)
        XCTAssertNotNil(resolve("claude-opus-4-6", "xhigh").notice)
        XCTAssertNil(resolve("claude-haiku-4-5-20251001", "low").effort)
        XCTAssertEqual(resolve("claude-demain-9", "high"), CTOWorkerLaunch(agent: .claude, model: "claude-demain-9", effort: "high"))
    }

    func testACustomModelStaysInTheDynamicGrid() throws {
        let snapshots: [SessionAgent: ChatableAgentConfigSnapshot] = [.claude: claude(try makeHome(catalogs: [("a-cc.json", Self.catalog, 0)]))]
        var settings = CTOWorkerSettings(agent: .claude, isDynamic: true)
        settings.setProfile(agent: .claude, model: "claude-demain-9", effort: "high", for: .simple, orchestrator: .claude, snapshots: snapshots)
        settings.setProfile(agent: .claude, model: "claude-opus-4-6", effort: "max", for: .complex, orchestrator: .claude, snapshots: snapshots)
        let saved = try JSONDecoder().decode(CTOWorkerSettings.self, from: JSONEncoder().encode(settings))
        let levels = saved.profiles(orchestrator: .claude, snapshots: snapshots)
        XCTAssertEqual(levels.map(\.model), ["claude-demain-9", "sonnet", "claude-opus-4-6", "claude-opus-4-6"])
        XCTAssertNil(levels[0].unavailableModel)
    }

    @MainActor func testMenusOfferExactModelsAndATypedIdentifier() throws {
        _ = NSApplication.shared
        let home = try makeHome(settings: #"{"model":"claude-opus-5-6"}"#, catalogs: [("a-cc.json", Self.catalog, 0)])
        let snapshot = claude(home)
        let popup = NSPopUpButton()
        ChatableAgentSelectors.populateModels(popup, snapshot: snapshot, selected: nil)
        XCTAssertEqual(popup.itemTitles.first, "Par défaut (Opus 5.6)")
        XCTAssertEqual(
            popup.itemArray.compactMap { $0.representedObject as? String },
            ["", "opus", "sonnet", "haiku", "fable"] + exactIDs + [ChatableAgentSelectors.customModelValue],
            "The configured exact model can still be pinned"
        )
        ChatableAgentSelectors.populateEfforts(popup, agent: .claude, model: "claude-haiku-4-5-20251001", snapshot: snapshot, selected: nil)
        XCTAssertEqual(popup.numberOfItems, 1, "A model without effort offers none")

        let ask = ChatableCustomModelPrompt.ask
        defer { ChatableCustomModelPrompt.ask = ask }
        ChatableCustomModelPrompt.ask = { "  claude-demain-9 \n" }
        XCTAssertEqual(ChatableAgentSelectors.chosenModel(ChatableAgentSelectors.customModelValue), "claude-demain-9")
        ChatableCustomModelPrompt.ask = { nil }
        XCTAssertNil(ChatableAgentSelectors.chosenModel(ChatableAgentSelectors.customModelValue))
        XCTAssertEqual(ChatableAgentSelectors.chosenModel("opus"), "opus")
        for refused in ["", "-p", "deux mots", "a;b", "$(x)"] {
            XCTAssertNil(ChatableCustomModelPrompt.identifier(refused), refused)
        }
    }

    @MainActor func testTypingAModelInTheWorkerSettingsRecordsIt() throws {
        _ = NSApplication.shared
        let snapshot = claude(try makeHome(catalogs: [("a-cc.json", Self.catalog, 0)]))
        let controller = CTOWorkerSettingsController(settings: .init(agent: .claude), orchestrator: .claude, snapshots: [.claude: snapshot])
        _ = controller.view
        let popup = controller.modelPopup
        func pickCustom() {
            popup.selectItem(at: popup.numberOfItems - 1)
            popup.sendAction(popup.action, to: popup.target)
        }

        let ask = ChatableCustomModelPrompt.ask
        defer { ChatableCustomModelPrompt.ask = ask }
        ChatableCustomModelPrompt.ask = { nil }
        pickCustom()
        XCTAssertNil(controller.settings.model(for: .claude))
        XCTAssertEqual(popup.indexOfSelectedItem, 0, "Giving up comes back to the previous choice")

        ChatableCustomModelPrompt.ask = { "claude-demain-9" }
        pickCustom()
        XCTAssertEqual(controller.settings.model(for: .claude), "claude-demain-9")
        XCTAssertEqual(popup.titleOfSelectedItem, "claude-demain-9")
    }
}
